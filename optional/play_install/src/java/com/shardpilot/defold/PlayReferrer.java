package com.shardpilot.defold;

import android.content.Context;

import com.android.installreferrer.api.InstallReferrerClient;
import com.android.installreferrer.api.InstallReferrerStateListener;
import com.android.installreferrer.api.ReferrerDetails;

import java.nio.ByteBuffer;
import java.nio.CharBuffer;
import java.nio.charset.CharacterCodingException;
import java.nio.charset.StandardCharsets;
import java.util.concurrent.ArrayBlockingQueue;
import java.util.concurrent.RejectedExecutionException;
import java.util.concurrent.ThreadPoolExecutor;
import java.util.concurrent.TimeUnit;

// One connection per attempt. The service callback only announces readiness.
// Only the host's next authorized update can ask for details.
public final class PlayReferrer implements InstallReferrerStateListener {
    private static final int PENDING = 0, READY = 1, UNSUPPORTED = 2, UNAVAILABLE = 3,
        FAILED = 4, MALFORMED = 5;
    // Bound outstanding binder calls even if the service ignores a timeout.
    private static final ThreadPoolExecutor READS = new ThreadPoolExecutor(
        0, 1, 30L, TimeUnit.SECONDS, new ArrayBlockingQueue<Runnable>(1),
        runnable -> {
            Thread thread = new Thread(runnable, "ShardPilotPlay");
            thread.setDaemon(true);
            return thread;
        });

    private int status = PENDING;
    private Runnable scheduled;
    private boolean closed;
    private boolean complete;
    private InstallReferrerClient client;
    private byte[] query;
    private long click;
    private long install;

    public void start(Context context) {
        try {
            client = InstallReferrerClient.newBuilder(context.getApplicationContext()).build();
            client.startConnection(this);
        } catch (RuntimeException failure) {
            close();
        }
    }

    @Override public synchronized void onInstallReferrerSetupFinished(int code) {
        if (closed || complete) return;
        switch (code) {
            case InstallReferrerClient.InstallReferrerResponse.OK:
                status = READY;
                break;
            case InstallReferrerClient.InstallReferrerResponse.FEATURE_NOT_SUPPORTED:
                status = UNSUPPORTED;
                break;
            default:
                status = UNAVAILABLE;
        }
    }

    @Override public synchronized void onInstallReferrerServiceDisconnected() {
        if (!closed && !complete) status = UNAVAILABLE;
    }

    public synchronized int poll() {
        if (closed) return UNAVAILABLE;
        if (complete) {
            closed = true;
            return status;
        }
        if (scheduled != null) return PENDING;
        if (status != READY) return status;
        scheduled = this::read;
        try {
            READS.execute(scheduled);
        } catch (RejectedExecutionException busy) {
            scheduled = null;
            return UNAVAILABLE;
        }
        return PENDING;
    }

    private void read() {
        InstallReferrerClient service;
        synchronized (this) {
            if (closed) return;
            if (status != READY) {
                complete = true;
                return;
            }
            // Transfer sole ownership to the worker. close() can now discard
            // the result without waiting on a service lock or the binder.
            service = client;
            client = null;
        }

        int result = FAILED;
        byte[] bytes = null;
        long clickSeconds = 0, installSeconds = 0;
        try {
            ReferrerDetails details = service.getInstallReferrer();
            String text = details.getInstallReferrer();
            if (text != null) {
                clickSeconds = details.getReferrerClickTimestampServerSeconds();
                installSeconds = details.getInstallBeginTimestampServerSeconds();
                if (text.length() <= 8192) {
                    ByteBuffer encoded = StandardCharsets.UTF_8.newEncoder().encode(CharBuffer.wrap(text));
                    if (encoded.remaining() <= 8192) {
                        bytes = new byte[encoded.remaining()];
                        encoded.get(bytes);
                    }
                }
                result = bytes == null ? MALFORMED : READY;
            }
        } catch (CharacterCodingException malformed) {
            result = MALFORMED;
        } catch (Exception failure) {
            result = FAILED;
        } finally {
            disconnect(service);
        }

        synchronized (this) {
            if (closed) return;
            query = bytes;
            click = clickSeconds;
            install = installSeconds;
            status = result;
            complete = true;
        }
    }

    private static void disconnect(InstallReferrerClient service) {
        if (service != null) {
            try {
                service.endConnection();
            } catch (RuntimeException ignored) {
                // A service that already disconnected needs no further work.
            }
        }
    }

    public void close() {
        InstallReferrerClient remaining;
        synchronized (this) {
            closed = true;
            query = null;
            if (scheduled != null) READS.remove(scheduled);
            remaining = client;
            client = null;
        }
        disconnect(remaining);
    }
}
