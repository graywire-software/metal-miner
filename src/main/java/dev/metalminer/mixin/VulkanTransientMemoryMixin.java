package dev.metalminer.mixin;

import com.mojang.renderpearl.backend.vulkan.VulkanCommandEncoder;
import com.mojang.renderpearl.backend.vulkan.VulkanTransientMemory;
import dev.metalminer.VulkanSync;
import org.jspecify.annotations.Nullable;
import org.lwjgl.system.MemoryStack;
import org.lwjgl.vulkan.VK12;
import org.lwjgl.vulkan.VkCommandBuffer;
import org.spongepowered.asm.mixin.Final;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Shadow;

@Mixin(value = VulkanTransientMemory.class, remap = false)
public abstract class VulkanTransientMemoryMixin implements VulkanSync.Transient {
    @Shadow @Final private VulkanCommandEncoder encoder;
    @Shadow private boolean anyCommandRecorded;
    @Shadow private @Nullable VkCommandBuffer commandBuffer;

    @Override public void metalminer$flush() {
        if (this.commandBuffer != null) {
            if (this.anyCommandRecorded) {
                try (MemoryStack stack = MemoryStack.stackPush()) {
                    VulkanCommandEncoder.memoryBarrier(this.commandBuffer, stack);
                }
            }
            VK12.vkEndCommandBuffer(this.commandBuffer);
            this.commandBuffer = null;
            this.anyCommandRecorded = false;
        }
    }

    @Override public void metalminer$reopen() {
        if (this.commandBuffer == null) {
            this.commandBuffer = this.encoder.allocateAndBeginTransientCommandBuffer();
            this.encoder.execute(this.commandBuffer);
            this.anyCommandRecorded = false;
        }
    }
}
