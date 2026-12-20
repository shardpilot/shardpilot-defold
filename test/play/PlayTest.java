import android.content.Context;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.TimeoutException;
import com.shardpilot.defold.PlayReferrer;
import static com.android.installreferrer.api.InstallReferrerClient.*;

public final class PlayTest {
    static PlayReferrer start() {
        PlayReferrer attempt = new PlayReferrer();
        attempt.start(new Context());
        return attempt;
    }

    static void expect(boolean ok) {
        if (!ok) throw new AssertionError();
    }

    static int read(PlayReferrer attempt) throws Exception {
        expect(attempt.poll() == 0);
        for (int i = 0; i < 200; ++i) {
            Thread.sleep(10);
            int result = attempt.poll();
            if (result != 0) return result;
        }
        throw new AssertionError("Play worker failed to finish");
    }

    static void heldRead() throws Exception {
        entered = new CountDownLatch(1);
        release = new CountDownLatch(1);
        ended = new CountDownLatch(2);
        PlayReferrer attempt = start();
        listener.onInstallReferrerSetupFinished(0);
        ExecutorService game = Executors.newSingleThreadExecutor();
        try {
            Future<Integer> first = game.submit(attempt::poll);
            expect(entered.await(2, TimeUnit.SECONDS));
            expect(first.get(1, TimeUnit.SECONDS) == 0);
            expect(game.submit(attempt::poll).get(1, TimeUnit.SECONDS) == 0);
            PlayReferrer queued = start();
            listener.onInstallReferrerSetupFinished(0);
            expect(game.submit(queued::poll).get(1, TimeUnit.SECONDS) == 0);
            game.submit(queued::close).get(1, TimeUnit.SECONDS);
            expect(queued.poll() == 3 && reads == 1);
            game.submit(attempt::close).get(1, TimeUnit.SECONDS);
            expect(attempt.poll() == 3);
        } catch (TimeoutException blocked) {
            throw new AssertionError("Game thread blocked by held Play read", blocked);
        } finally {
            release.countDown();
            game.shutdownNow();
        }
        expect(ended.await(2, TimeUnit.SECONDS));
        expect(attempt.poll() == 3 && reads == 1 && closes == 2);
        entered = release = ended = null;
        reads = closes = 0;
    }

    public static void main(String[] args) throws Exception {
        heldRead();
        PlayReferrer attempt = start();
        expect(attempt.poll() == 0 && reads == 0);
        listener.onInstallReferrerSetupFinished(0);
        expect(reads == 0);
        attempt.close();
        listener.onInstallReferrerSetupFinished(0);
        expect(attempt.poll() == 3 && reads == 0 && closes == 1);

        attempt = start();
        listener.onInstallReferrerSetupFinished(2);
        expect(attempt.poll() == 2);
        attempt.close();
        attempt = start();
        listener.onInstallReferrerServiceDisconnected();
        expect(attempt.poll() == 3);
        attempt.close();
        expect(closes == 3 && reads == 0);

        startFails = true;
        attempt = start();
        expect(attempt.poll() == 3 && closes == 4);
        startFails = false;
        synchronous = true;
        readFails = true;
        expect(read(start()) == 4 && reads == 1 && closes == 5);
        readFails = false;
        query = "\ud800";
        expect(read(start()) == 5);
        query = "sp_token=test";
        attempt = start();
        expect(read(attempt) == 1 && attempt.poll() == 3);
        attempt.close();
        expect(reads == 3 && closes == 7);
        System.out.println("Play service lifecycle passed");
    }
}
