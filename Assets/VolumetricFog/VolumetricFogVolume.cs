using System.Collections.Generic;
using UnityEngine;

[ExecuteAlways]
public sealed class VolumetricFogVolume : MonoBehaviour
{
    public enum Shape
    {
        Box,
        Sphere
    }

    private static readonly List<VolumetricFogVolume> ActiveVolumes = new();

    [Header("Volume")]
    public Shape shape = Shape.Box;
    [Min(0f)] public float density = 0.8f;
    [Min(0f)] public float edgeFade = 0.2f;
    public Color fogColor = new(0.72f, 0.8f, 0.9f, 1f);

    [Header("Density noise")]
    [Min(0f)] public float mainNoiseAmount = 0.55f;
    [Min(0f)] public float detailNoiseAmount = 0.25f;
    [Min(0.001f)] public float mainNoiseScale = 0.7f;
    [Min(0.001f)] public float detailNoiseScale = 2.5f;
    public Vector3 noiseVelocity = new(0.03f, 0f, 0.02f);

    private void OnEnable()
    {
        if (!ActiveVolumes.Contains(this))
            ActiveVolumes.Add(this);
    }

    private void OnDisable()
    {
        ActiveVolumes.Remove(this);
    }

    private void OnValidate()
    {
        density = Mathf.Max(0f, density);
        edgeFade = Mathf.Max(0f, edgeFade);
        mainNoiseAmount = Mathf.Max(0f, mainNoiseAmount);
        detailNoiseAmount = Mathf.Max(0f, detailNoiseAmount);
        mainNoiseScale = Mathf.Max(0.001f, mainNoiseScale);
        detailNoiseScale = Mathf.Max(0.001f, detailNoiseScale);
    }

    internal static int CopyActive(VolumetricFogVolume[] destination)
    {
        int count = Mathf.Min(ActiveVolumes.Count, destination.Length);
        int written = 0;

        for (int i = 0; i < ActiveVolumes.Count && written < count; i++)
        {
            VolumetricFogVolume volume = ActiveVolumes[i];
            if (volume != null && volume.isActiveAndEnabled)
                destination[written++] = volume;
        }

        return written;
    }
}
