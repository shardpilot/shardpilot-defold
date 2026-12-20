package com.android.installreferrer.api;

public class ReferrerDetails {
    public String getInstallReferrer() { return InstallReferrerClient.query; }
    public long getReferrerClickTimestampServerSeconds() { return 10L; }
    public long getInstallBeginTimestampServerSeconds() { return 20L; }
}
