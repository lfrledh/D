# Z-Image-Turbo · offline component check

This engine is registered with supply disabled. No full model has been loaded. The declared full-memory budget sums the original file sizes and an uncalibrated 8 GiB workspace provision. There is no admission result for physical hardware, no low-memory plan and no image-quality claim.

The immutable source revision and license are in the model directory. Use a fresh directory containing only its verified tokenizer subdirectory. Run Reference/reference.py on that directory with PyTorch 2.10.0, Transformers 4.57.6 and Diffusers 0.37.1 offline. The script constructs random small FP32 models (seed 20261228). It does not fetch weights. Set D_TEST_TURBO_COMPONENTS to the resulting directory and run TurboComponentTests using the Metal-capable Swift build. Without that fixture the numerical case is skipped.

Token IDs and masks must match exactly. For text features, the denoiser, the flow schedule, one Euler step and the VAE output, compare each finite element against the independent reference using 1e-4 absolute plus 1e-3 relative error. Supply each component its own reference inputs. The model uses the same tokenizer and text encoder as the existing image path, with thinking enabled, and consumes the penultimate hidden state. The production precision and 19 original files still require a full-device validation before any supply decision.
