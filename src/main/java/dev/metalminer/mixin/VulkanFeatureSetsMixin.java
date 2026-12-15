package dev.metalminer.mixin;

import com.mojang.renderpearl.backend.vulkan.VulkanFeatureSets;
import com.mojang.renderpearl.backend.vulkan.init.FeatureSet;
import org.lwjgl.vulkan.EXTMetalObjects;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfoReturnable;
import java.util.Set;

@Mixin(value = VulkanFeatureSets.class, remap = false)
public abstract class VulkanFeatureSetsMixin {
    @Inject(method = "optionalFeatureSets", at = @At("RETURN"))
    private static void metalminer$enableMetalObjects(CallbackInfoReturnable<Set<FeatureSet>> cir) {
        cir.getReturnValue().add(new FeatureSet("EXT Metal Objects", Set.of(EXTMetalObjects.VK_EXT_METAL_OBJECTS_EXTENSION_NAME), Set.of()));
    }
}
