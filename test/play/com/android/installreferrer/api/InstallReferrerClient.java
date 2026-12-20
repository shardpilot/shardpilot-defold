package com.android.installreferrer.api;

import android.content.Context;

public final class InstallReferrerClient {
    public interface InstallReferrerResponse {
        int OK = 0;
        int FEATURE_NOT_SUPPORTED = 2;
    }

    public static InstallReferrerStateListener listener;
    public static int reads, closes;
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

    public ReferrerDetails getInstallReferrer() throws Exception {
        reads++;
        if (readFails) throw new Exception();
        return new ReferrerDetails();
    }

    public void endConnection() { closes++; }
}
