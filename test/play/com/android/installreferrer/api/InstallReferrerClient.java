package com.android.installreferrer.api;

import android.content.Context;
import java.util.concurrent.CountDownLatch;

public final class InstallReferrerClient {
    public interface InstallReferrerResponse {
        int OK = 0;
        int FEATURE_NOT_SUPPORTED = 2;
    }

    public static InstallReferrerStateListener listener;
    public static volatile int reads, closes;
    public static CountDownLatch entered, release, ended;
    public static boolean readFails, startFails, synchronous;
    public static String query = "sp_token=test";

    public static final class Builder {
        public InstallReferrerClient build() { return new InstallReferrerClient(); }
    }

    public static Builder newBuilder(Context context) { return new Builder(); }

    public void startConnection(InstallReferrerStateListener callback) {
        if (startFails) throw new IllegalStateException();
        listener = callback;
        if (synchronous) callback.onInstallReferrerSetupFinished(0);
    }

    public synchronized ReferrerDetails getInstallReferrer() throws Exception {
        reads++;
        if (entered != null) {
            entered.countDown();
            release.await();
        }
        if (readFails) throw new Exception();
        return new ReferrerDetails();
    }

    public synchronized void endConnection() {
        closes++;
        if (ended != null) ended.countDown();
    }
}
