using UnityEngine;
using UnityEngine.Rendering;
using UnityEngine.Rendering.RenderGraphModule;
using UnityEngine.Rendering.Universal;

public sealed class VolumetricFogRendererFeature : ScriptableRendererFeature
{
    private const int MaxVolumes = 8;

    [SerializeField] private Shader fogShader;
    [SerializeField, Range(8, 128)] private int rayMarchSteps = 48;
    [SerializeField, Min(0f)] private float extinction = 1f;
    [SerializeField, Min(0f)] private float scattering = 1f;
    [SerializeField, Range(-0.99f, 0.99f)] private float anisotropy;
    [SerializeField, Min(0f)] private float lightIntensity = 1f;

    private Material material;
    private FogPass pass;
    private readonly VolumetricFogVolume[] volumes = new VolumetricFogVolume[MaxVolumes];
    private readonly Matrix4x4[] worldToLocal = new Matrix4x4[MaxVolumes];
    private readonly Vector4[] shapeDensityFade = new Vector4[MaxVolumes];
    private readonly Vector4[] colorNoise = new Vector4[MaxVolumes];
    private readonly Vector4[] noiseScaleVelocityX = new Vector4[MaxVolumes];
    private readonly Vector4[] noiseVelocityYZ = new Vector4[MaxVolumes];

    public override void Create()
    {
        CoreUtils.Destroy(material);
        material = fogShader != null ? CoreUtils.CreateEngineMaterial(fogShader) : null;
        pass = new FogPass { renderPassEvent = RenderPassEvent.BeforeRenderingPostProcessing };
        pass.ConfigureInput(ScriptableRenderPassInput.Depth);
        pass.requiresIntermediateTexture = true;
    }

    public override void AddRenderPasses(ScriptableRenderer renderer, ref RenderingData renderingData)
    {
        int volumeCount = VolumetricFogVolume.CopyActive(volumes);
        if (material == null || volumeCount == 0)
            return;

        int count = 0;
        for (int i = 0; i < volumeCount; i++)
        {
            VolumetricFogVolume volume = volumes[i];
            Transform volumeTransform = volume.transform;
            worldToLocal[count] = volumeTransform.worldToLocalMatrix;
            shapeDensityFade[count] = new Vector4(
                volume.shape == VolumetricFogVolume.Shape.Sphere ? 1f : 0f,
                volume.density,
                volume.edgeFade,
                0f);
            colorNoise[count] = new Vector4(
                volume.fogColor.linear.r,
                volume.fogColor.linear.g,
                volume.fogColor.linear.b,
                volume.mainNoiseAmount);
            noiseScaleVelocityX[count] = new Vector4(
                volume.mainNoiseScale,
                volume.detailNoiseScale,
                volume.noiseVelocity.x,
                volume.noiseVelocity.y);
            noiseVelocityYZ[count] = new Vector4(volume.noiseVelocity.z, volume.detailNoiseAmount, 0f, 0f);
            count++;
        }

        material.SetInt("_VolumeCount", count);
        material.SetInt("_RayMarchSteps", Mathf.Clamp(rayMarchSteps, 8, 128));
        material.SetFloat("_Extinction", Mathf.Max(0f, extinction));
        material.SetFloat("_Scattering", Mathf.Max(0f, scattering));
        material.SetFloat("_Anisotropy", Mathf.Clamp(anisotropy, -0.99f, 0.99f));
        material.SetFloat("_LightIntensity", Mathf.Max(0f, lightIntensity));

        Color mainLightColor = Color.black;
        Vector3 mainLightDirection = Vector3.forward;
        int mainLightIndex = renderingData.lightData.mainLightIndex;
        if (mainLightIndex >= 0 && mainLightIndex < renderingData.lightData.visibleLights.Length)
        {
            VisibleLight mainLight = renderingData.lightData.visibleLights[mainLightIndex];
            mainLightColor = mainLight.finalColor;
            mainLightDirection = -mainLight.localToWorldMatrix.GetColumn(2);
        }

        material.SetVector("_FogLightColor", new Vector4(
            mainLightColor.r, mainLightColor.g, mainLightColor.b, 1f));
        material.SetVector("_FogLightDirection", mainLightDirection);
        Camera camera = renderingData.cameraData.camera;
        material.SetFloat("_Orthographic", camera.orthographic ? 1f : 0f);
        material.SetVector("_CameraForwardWS", camera.transform.forward);
        material.SetMatrixArray("_WorldToLocal", worldToLocal);
        material.SetVectorArray("_ShapeDensityFade", shapeDensityFade);
        material.SetVectorArray("_ColorNoise", colorNoise);
        material.SetVectorArray("_NoiseScaleVelocityX", noiseScaleVelocityX);
        material.SetVectorArray("_NoiseVelocityYZ", noiseVelocityYZ);

        pass.Setup(material);
        renderer.EnqueuePass(pass);
    }

    protected override void Dispose(bool disposing)
    {
        CoreUtils.Destroy(material);
    }

    private sealed class FogPass : ScriptableRenderPass
    {
        private Material material;

        public void Setup(Material value) => material = value;

        public override void RecordRenderGraph(RenderGraph renderGraph, ContextContainer frameData)
        {
            UniversalResourceData resources = frameData.Get<UniversalResourceData>();
            if (resources.isActiveTargetBackBuffer || !resources.cameraDepthTexture.IsValid())
                return;

            TextureHandle source = resources.activeColorTexture;
            TextureHandle destination = renderGraph.CreateTexture(renderGraph.GetTextureDesc(source));
            using (var builder = renderGraph.AddRasterRenderPass<PassData>(
                       "Volumetric Fog Ray March", out PassData passData))
            {
                passData.source = source;
                passData.depth = resources.cameraDepthTexture;
                passData.material = material;
                builder.UseTexture(passData.source, AccessFlags.Read);
                builder.UseTexture(passData.depth, AccessFlags.Read);
                builder.SetRenderAttachment(destination, 0, AccessFlags.WriteAll);
                builder.SetRenderFunc(static (PassData data, RasterGraphContext context) =>
                    Blitter.BlitTexture(context.cmd, data.source,
                        new Vector4(1f, 1f, 0f, 0f), data.material, 0));
            }

            resources.cameraColor = destination;
        }

        private sealed class PassData
        {
            public TextureHandle source;
            public TextureHandle depth;
            public Material material;
        }
    }
}
