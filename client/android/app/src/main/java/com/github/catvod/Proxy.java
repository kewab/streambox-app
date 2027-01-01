package com.github.catvod;

public final class Proxy {
    private static volatile int port = -1;

    private Proxy() {}

    public static void set(int port) {
        Proxy.port = port;
    }

    public static int getPort() {
        return port;
    }

    public static String getUrl(boolean local) {
        return "http://127.0.0.1:" + port + "/proxy";
    }

    public static String getUrl() {
        return getUrl(true);
    }
}
