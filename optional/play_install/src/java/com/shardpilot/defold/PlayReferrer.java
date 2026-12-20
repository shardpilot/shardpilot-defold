package com.shardpilot.defold;

import android.content.Context;

import com.android.installreferrer.api.InstallReferrerClient;
import com.android.installreferrer.api.InstallReferrerStateListener;
import com.android.installreferrer.api.ReferrerDetails;

import java.nio.ByteBuffer;
import java.nio.CharBuffer;
import java.nio.charset.CharacterCodingException;
import java.nio.charset.StandardCharsets;

// One connection per attempt. The service callback only announces readiness.
// Only the host's next authorized update can ask for details.
public final class PlayReferrer implements InstallReferrerStateListener {
    private static final int PENDING = 0, READY = 1, UNSUPPORTED = 2, UNAVAILABLE = 3,
        FAILED = 4, MALFORMED = 5;
    private volatile int status = PENDING;
    private InstallReferrerClient client;
    private byte[] query;
    private long click;
    private long install;

    public void start(Context context) {
        try {
            client = InstallReferrerClient.newBuilder(context.getApplicationContext()).build();
            client.startConnection(this);
        } catch (RuntimeException failure) {
            status = UNAVAILABLE;
            close();
        }
    }

    @Override public void onInstallReferrerSetupFinished(int code) {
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

    @Override public void onInstallReferrerServiceDisconnected() {
        status = UNAVAILABLE;
    }

    public int poll() {
        int state = status;
        if (client == null) return UNAVAILABLE;
        if (state != READY) return state;
        try {
            ReferrerDetails details = client.getInstallReferrer();
            String text = details.getInstallReferrer();
            if (text == null) return FAILED;
            click = details.getReferrerClickTimestampServerSeconds();
            install = details.getInstallBeginTimestampServerSeconds();
            if (text.length() > 8192) return MALFORMED;
            ByteBuffer bytes = StandardCharsets.UTF_8.newEncoder().encode(CharBuffer.wrap(text));
            if (bytes.remaining() > 8192) return MALFORMED;
            query = new byte[bytes.remaining()];
            bytes.get(query);
            return READY;
        } catch (CharacterCodingException malformed) {
            return MALFORMED;
        } catch (Exception failure) {
            return FAILED;
        } finally {
            disconnect();
        }
    }

    private void disconnect() {
        InstallReferrerClient old = client;
        client = null;
        if (old != null) {
            try {
                old.endConnection();
            } catch (RuntimeException ignored) {
                // A service that already disconnected needs no further work.
            }
        }
    }

    public void close() {
        query = null;
        disconnect();
    }
}
