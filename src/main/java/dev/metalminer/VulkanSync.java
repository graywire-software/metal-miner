package dev.metalminer;

public final class VulkanSync {
    private VulkanSync() {}
    public interface Encoder {
        void metalminer$flushAndSubmit();
    }
    public interface Transient {
        void metalminer$flush();
        void metalminer$reopen();
    }
}
