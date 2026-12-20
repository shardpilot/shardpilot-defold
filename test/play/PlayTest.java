import android.content.Context;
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

    public static void main(String[] args) {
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
        expect(start().poll() == 4 && reads == 1 && closes == 5);
        readFails = false;
        query = "\ud800";
        expect(start().poll() == 5);
        query = "sp_token=test";
        attempt = start();
        expect(attempt.poll() == 1 && attempt.poll() == 3);
        attempt.close();
        expect(reads == 3 && closes == 7);
        System.out.println("Play service lifecycle passed");
    }
}
