package dev.metalminer.mixin;

import com.mojang.renderpearl.backend.vulkan.VulkanCommandEncoder;
import com.mojang.renderpearl.backend.vulkan.VulkanDevice;
import com.mojang.renderpearl.backend.vulkan.VulkanQueue;
import com.mojang.renderpearl.backend.vulkan.VulkanTransientMemory;
import dev.metalminer.VulkanSync;
import org.spongepowered.asm.mixin.Final;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Shadow;

@Mixin(value = VulkanCommandEncoder.class, remap = false)
public abstract class VulkanCommandEncoderMixin implements VulkanSync.Encoder {
    @Shadow @Final private VulkanDevice device;
    @Shadow @Final private VulkanTransientMemory transientMemory;
    @Shadow private VulkanQueue.Submission submissionBuilder;
    @Shadow protected abstract void endCommandBuffer();

    @Override public void metalminer$flushAndSubmit() {
        ((VulkanSync.Transient) (Object) this.transientMemory).metalminer$flush();
        this.endCommandBuffer();
        this.submissionBuilder.close();
        this.submissionBuilder = this.device.graphicsQueue().beginSubmit();
        ((VulkanSync.Transient) (Object) this.transientMemory).metalminer$reopen();
    }
}
