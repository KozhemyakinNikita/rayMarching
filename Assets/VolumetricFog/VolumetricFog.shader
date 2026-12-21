Shader "Hidden/VolumetricFog/RayMarch"
{
    SubShader
    {
        Tags { "RenderPipeline" = "UniversalPipeline" }
        ZWrite Off
        ZTest Always
        Cull Off

        Pass
        {
            Name "Volumetric Fog"

            HLSLPROGRAM
            #pragma vertex Vert
            #pragma fragment Frag
            #pragma target 4.5
            #pragma multi_compile_fragment _ _MAIN_LIGHT_SHADOWS _MAIN_LIGHT_SHADOWS_CASCADE
            #pragma multi_compile_fragment _ _SHADOWS_SOFT _SHADOWS_SOFT_LOW _SHADOWS_SOFT_MEDIUM _SHADOWS_SOFT_HIGH

            #include "Packages/com.unity.render-pipelines.universal/ShaderLibrary/Core.hlsl"
            #include "Packages/com.unity.render-pipelines.universal/ShaderLibrary/DeclareDepthTexture.hlsl"
            // This fullscreen pass has no interpolated screen-space shadow coordinate.
            // Force URP to use the world-space shadow map path for every shadow variant.
            #define _SURFACE_TYPE_TRANSPARENT 1
            #include "Packages/com.unity.render-pipelines.universal/ShaderLibrary/Lighting.hlsl"

            TEXTURE2D_X(_BlitTexture);

            #define MAX_VOLUMES 8
            float4x4 _WorldToLocal[MAX_VOLUMES];
            float4 _ShapeDensityFade[MAX_VOLUMES];
            float4 _ColorNoise[MAX_VOLUMES];
            float4 _NoiseScaleVelocityX[MAX_VOLUMES];
            float4 _NoiseVelocityYZ[MAX_VOLUMES];
            int _VolumeCount;
            int _RayMarchSteps;
            float _Extinction;
            float _Scattering;
            float _Anisotropy;
            float _LightIntensity;
            float3 _FogLightColor;
            float3 _FogLightDirection;
            float _Orthographic;
            float3 _CameraForwardWS;

            struct Attributes
            {
                uint vertexID : SV_VertexID;
                UNITY_VERTEX_INPUT_INSTANCE_ID
            };

            struct Varyings
            {
                float4 positionCS : SV_POSITION;
                float2 uv : TEXCOORD0;
                UNITY_VERTEX_OUTPUT_STEREO
            };

            Varyings Vert(Attributes input)
            {
                Varyings output;
                UNITY_SETUP_INSTANCE_ID(input);
                UNITY_INITIALIZE_VERTEX_OUTPUT_STEREO(output);
                output.positionCS = GetFullScreenTriangleVertexPosition(input.vertexID);
                output.uv = GetFullScreenTriangleTexCoord(input.vertexID);
                return output;
            }

            float Hash31(float3 p)
            {
                p = frac(p * 0.1031);
                p += dot(p, p.yzx + 33.33);
                return frac((p.x + p.y) * p.z);
            }

            float ValueNoise(float3 p)
            {
                float3 cell = floor(p);
                float3 f = frac(p);
                f = f * f * (3.0 - 2.0 * f);

                float a = Hash31(cell);
                float b = Hash31(cell + float3(1, 0, 0));
                float c = Hash31(cell + float3(0, 1, 0));
                float d = Hash31(cell + float3(1, 1, 0));
                float e = Hash31(cell + float3(0, 0, 1));
                float f1 = Hash31(cell + float3(1, 0, 1));
                float g = Hash31(cell + float3(0, 1, 1));
                float h = Hash31(cell + float3(1, 1, 1));

                return lerp(lerp(lerp(a, b, f.x), lerp(c, d, f.x), f.y),
                            lerp(lerp(e, f1, f.x), lerp(g, h, f.x), f.y), f.z) * 2.0 - 1.0;
            }

            bool IntersectVolume(float3 ro, float3 rd, int index, out float tEnter, out float tExit)
            {
                float3 localOrigin = mul(_WorldToLocal[index], float4(ro, 1.0)).xyz;
                float3 localDirection = mul((float3x3)_WorldToLocal[index], rd);

                if (_ShapeDensityFade[index].x > 0.5)
                {
                    float a = dot(localDirection, localDirection);
                    float b = dot(localOrigin, localDirection);
                    float c = dot(localOrigin, localOrigin) - 0.25;
                    float discriminant = b * b - a * c;
                    if (discriminant <= 0.0)
                    {
                        tEnter = tExit = 0.0;
                        return false;
                    }
                    float root = sqrt(discriminant);
                    tEnter = (-b - root) / a;
                    tExit = (-b + root) / a;
                    return tExit > max(tEnter, 0.0);
                }

                float3 directionSign = lerp(1.0, -1.0, step(0.0, -localDirection));
                float3 safeDirection = directionSign * max(abs(localDirection), 1e-6);
                float3 t0 = (-0.5 - localOrigin) / safeDirection;
                float3 t1 = (0.5 - localOrigin) / safeDirection;
                float3 nearT = min(t0, t1);
                float3 farT = max(t0, t1);
                tEnter = max(nearT.x, max(nearT.y, nearT.z));
                tExit = min(farT.x, min(farT.y, farT.z));
                return tExit > max(tEnter, 0.0);
            }

            float BoundaryFade(float3 localPosition, float isSphere, float width)
            {
                if (width <= 1e-5)
                    return 1.0;

                float distanceToEdge = isSphere > 0.5
                    ? 0.5 - length(localPosition)
                    : min(0.5 - abs(localPosition.x), min(0.5 - abs(localPosition.y), 0.5 - abs(localPosition.z)));
                return smoothstep(0.0, width, max(distanceToEdge, 0.0));
            }

            float SampleVolumeDensity(float3 worldPosition, int index, float timeValue)
            {
                float3 localPosition = mul(_WorldToLocal[index], float4(worldPosition, 1.0)).xyz;
                bool inside = _ShapeDensityFade[index].x > 0.5
                    ? length(localPosition) <= 0.5
                    : max(abs(localPosition.x), max(abs(localPosition.y), abs(localPosition.z))) <= 0.5;
                if (!inside)
                    return 0.0;

                float4 noiseSettings = _NoiseScaleVelocityX[index];
                float3 velocity = float3(noiseSettings.zw, _NoiseVelocityYZ[index].x);
                float3 flow = velocity * timeValue;
                float mainNoise = ValueNoise((worldPosition + flow) * noiseSettings.x);
                float detailNoise = ValueNoise((worldPosition + flow * 1.7) * noiseSettings.y);
                float density = _ShapeDensityFade[index].y
                    * saturate(1.0 + _ColorNoise[index].w * mainNoise
                              + _NoiseVelocityYZ[index].y * detailNoise);
                return density * BoundaryFade(localPosition,
                    _ShapeDensityFade[index].x,
                    _ShapeDensityFade[index].z);
            }

            float GetLightViewCosine(float3 rayDirection)
            {
                // TODO: Compute the cosine between incoming light and view directions.
                float3 incomingDirection = -normalize(_FogLightDirection);
                float3 viewDirection = -rayDirection;
                return clamp(dot(incomingDirection, viewDirection), -1.0, 1.0);
            }

            float HenyeyGreenstein(float cosTheta, float g)
            {
                // TODO: Implement the Henyey-Greenstein phase function.
                float gSquared = g * g;
                float angularTerm = 1.0 + gSquared - 2.0 * g * cosTheta;
                return (1.0 - gSquared) / (4.0 * PI * angularTerm * sqrt(angularTerm));
            }

            float3 EvaluateIncidentLight(float3 worldPosition)
            {
                // TODO: Read the main light and apply its shadow attenuation.
                float4 shadowCoord = TransformWorldToShadowCoord(worldPosition);
                Light mainLight = GetMainLight(shadowCoord);
                return _FogLightColor * (_LightIntensity * mainLight.shadowAttenuation);
            }

            float3 EvaluateScattering(float density, float cosTheta, float3 fogColor,
                                      float3 incidentLight)
            {
                // TODO: Compute the local scattered-light contribution.
                float phase = HenyeyGreenstein(cosTheta, _Anisotropy);
                return (_Scattering * density * phase) * fogColor * incidentLight;
            }

            
			float4 Frag(Varyings input) : SV_Target
			{
				UNITY_SETUP_STEREO_EYE_INDEX_POST_VERTEX(input);

				// Get screen UV and sample the original scene color.
				float2 uv = UnityStereoTransformScreenSpaceTex(input.uv);
				float4 sceneColor = SAMPLE_TEXTURE2D_X(
					_BlitTexture, sampler_LinearClamp, uv);

				// Reconstruct world-space position from the scene depth.
				float rawDepth = SampleSceneDepth(uv);
				float3 scenePosition = ComputeWorldSpacePosition(
					uv, rawDepth, UNITY_MATRIX_I_VP);

				// Get camera position and construct the view ray.
				float3 cameraPosition = GetCameraPositionWS();
				float3 rayVector = scenePosition - cameraPosition;
				float rayLength = length(rayVector);

				// TODO 1:
				// Handle the case when there are no fog volumes
				// or the ray length is too small.

				if (_VolumeCount <= 0 || rayLength <= 1e-4)
					return sceneColor;

				// TODO 2:
				// Calculate the normalized view ray direction.
				//
				// For orthographic cameras:
				// - Use _CameraForwardWS as the ray direction.
				// - Recalculate the ray origin and ray length.

				float3 rayDirection = rayVector / rayLength;
				if (_Orthographic > 0.5)
				{
					rayDirection = normalize(_CameraForwardWS);
					rayLength = max(dot(rayVector, rayDirection), 0.0);
					cameraPosition = scenePosition - rayDirection * rayLength;
				}

				// TODO 3:
				// Find intersections between the view ray and fog volumes.
				//
				// Use IntersectVolume() for each volume.
				// Store the entry and exit distances.
				// Clamp the distances to the visible scene depth.
				// Calculate the total length of all active volume segments.

				float2 segments[MAX_VOLUMES];
				int segmentCount = 0;
				for (int volumeIndex = 0; volumeIndex < _VolumeCount; volumeIndex++)
				{
					float tEnter, tExit;
					if (_ShapeDensityFade[volumeIndex].y <= 0.0 ||
						!IntersectVolume(cameraPosition, rayDirection, volumeIndex, tEnter, tExit))
						continue;

					tEnter = max(tEnter, 0.0);
					tExit = min(tExit, rayLength);
					if (tExit <= tEnter)
						continue;

					segments[segmentCount] = float2(tEnter, tExit);
					segmentCount++;
				}

				if (segmentCount == 0)
					return sceneColor;

				for (int left = 0; left < segmentCount - 1; left++)
				{
					for (int right = left + 1; right < segmentCount; right++)
					{
						if (segments[left].x <= segments[right].x)
							continue;

						float2 earlier = segments[right];
						segments[right] = segments[left];
						segments[left] = earlier;
					}
				}

				int mergedCount = 1;
				for (int inputSegmentIndex = 1; inputSegmentIndex < segmentCount; inputSegmentIndex++)
				{
					float2 segment = segments[inputSegmentIndex];
					int last = mergedCount - 1;
					if (segment.x <= segments[last].y)
					{
						segments[last].y = max(segments[last].y, segment.y);
					}
					else
					{
						segments[mergedCount] = segment;
						mergedCount++;
					}
				}

				float totalLength = 0.0;
				for (int lengthIndex = 0; lengthIndex < mergedCount; lengthIndex++)
					totalLength += segments[lengthIndex].y - segments[lengthIndex].x;

				// TODO 4:
				// Calculate the ray marching step length.
				//
				// Distribute the requested number of samples
				// (_RayMarchSteps) across the active volume segments.

				int extraSteps = _RayMarchSteps - mergedCount;
				float remainingLength = totalLength;

				// TODO 5:
				// Initialize ray marching accumulation variables:
				// - Transmittance
				// - Accumulated fog radiance
				// - Animation time

				float transmittance = 1.0;
				float3 fogRadiance = 0.0;
				float timeValue = _Time.y;

				// TODO 6:
				// March along the view ray through the fog volumes.
				//
				// For each sample:
				// - Calculate the current world-space position.
				// - Sample density from all intersected fog volumes.
				// - Combine density and fog color.
				// - Skip samples with negligible density.

				for (int segmentIndex = 0; segmentIndex < mergedCount; segmentIndex++)
				{
					float2 segment = segments[segmentIndex];
					float segmentLength = segment.y - segment.x;
					int segmentExtra = segmentIndex == mergedCount - 1
						? extraSteps
						: min(extraSteps, (int)round(extraSteps * segmentLength / remainingLength));
					int segmentSteps = 1 + segmentExtra;
					float stepLength = segmentLength / segmentSteps;
					extraSteps -= segmentExtra;
					remainingLength -= segmentLength;

					for (int stepIndex = 0; stepIndex < segmentSteps; stepIndex++)
					{
						float t = segment.x + (stepIndex + 0.5) * stepLength;
						float3 worldPosition = cameraPosition + t * rayDirection;
						float density = 0.0;
						float3 weightedColor = 0.0;
						for (int volumeIndex = 0; volumeIndex < _VolumeCount; volumeIndex++)
						{
							float volumeDensity = SampleVolumeDensity(worldPosition, volumeIndex, timeValue);
							density += volumeDensity;
							weightedColor += volumeDensity * _ColorNoise[volumeIndex].rgb;
						}

						if (density <= 1e-6)
							continue;

				// TODO 7:
				// Calculate the angle between the view direction
				// and the direction towards the light source.
				//
				// Use GetLightViewCosine().

						if (_Scattering > 0.0)
						{
							float cosTheta = GetLightViewCosine(rayDirection);

				// TODO 8:
				// Evaluate incident light at the current sample position.
				//
				// Cast an auxiliary ray from the sample position
				// towards the main light source.
				// Check whether the auxiliary ray intersects fog volumes.
				// Integrate fog density along this light ray.
				// Calculate light transmittance.
				// Apply main light shadow attenuation using URP shadows.
				//
				// Use EvaluateIncidentLight().

							float3 incidentLight = EvaluateIncidentLight(worldPosition);
							if (any(incidentLight > 0.0) && _Extinction > 0.0)
							{
								const int lightSteps = 8;
								float3 lightDirection = normalize(_FogLightDirection);
								float lightOpticalDepth = 0.0;
								for (int volumeIndex = 0; volumeIndex < _VolumeCount; volumeIndex++)
								{
									float lightEnter, lightExit;
									if (_ShapeDensityFade[volumeIndex].y <= 0.0 ||
										!IntersectVolume(worldPosition, lightDirection, volumeIndex, lightEnter, lightExit))
										continue;

									lightEnter = max(lightEnter, 0.0);
									float lightStepLength = (lightExit - lightEnter) / lightSteps;
									for (int lightStep = 0; lightStep < lightSteps; lightStep++)
									{
										float distanceToSample = lightEnter + (lightStep + 0.5) * lightStepLength;
										float3 lightSample = worldPosition + distanceToSample * lightDirection;
										lightOpticalDepth += SampleVolumeDensity(lightSample, volumeIndex, timeValue)
											* lightStepLength;
									}
								}

								incidentLight *= exp(-_Extinction * lightOpticalDepth);
							}

				// TODO 9:
				// Calculate the Henyey-Greenstein phase function.
				//
				// Use HenyeyGreenstein().

				// TODO 10:
				// Calculate local scattered light contribution.
				//
				// Combine:
				// - Local fog density
				// - Fog color
				// - Incident light
				// - Scattering coefficient
				// - Phase function
				//
				// Use EvaluateScattering().

							float3 fogColor = weightedColor / density;
							float3 scatteredLight = EvaluateScattering(density, cosTheta, fogColor, incidentLight);

				// TODO 11:
				// Integrate scattered light along the view ray.
				//
				// Accumulate fog radiance using the current
				// transmittance and ray marching step length.
				// Update transmittance using the extinction coefficient.

							fogRadiance += transmittance * scatteredLight * stepLength;
						}

						transmittance *= exp(-_Extinction * density * stepLength);
					}
				}

				// TODO 12:
				// Composite the accumulated fog radiance
				// with the original scene color.
				//
				// Return the final color.

				return float4(transmittance * sceneColor.rgb + fogRadiance, sceneColor.a);
			}
            ENDHLSL
        }
    }
}
