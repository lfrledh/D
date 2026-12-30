# Z-Image-Turbo · D 1.1

The 1.1 branch offers this model to Quick and workflow nodes. Both use an installed model identity. The command line remains unavailable. The engine reads 19 original files and supports resident and layered execution at the same precision. Both estimates include an 8 GiB workspace allowance. The resident estimate uses all source bytes, while the layered estimate uses the largest stage including both the input buffer and MLX storage for a loaded layer. They are admission estimates. They do not measure peak memory.

## Offline component checks

The immutable source revision and license are in the model directory. Use a fresh directory containing only its verified tokenizer subdirectory. Run Reference/reference.py on that directory with PyTorch 2.10.0, Transformers 4.57.6 and Diffusers 0.37.1 offline. The script constructs random small FP32 models (seed 20261228). It does not fetch weights. Set D_TEST_TURBO_COMPONENTS to the resulting directory and run TurboComponentTests using the Metal-capable Swift build. Without that fixture the numerical case is skipped.

Token IDs and masks must match exactly. For text features, the denoiser, the flow schedule, one Euler step and the VAE output, compare each finite element against the independent reference using 1e-4 absolute plus 1e-3 relative error. Supply each component its own reference inputs. The model uses the same tokenizer and text encoder as the existing image path, with thinking enabled, and consumes the penultimate hidden state. Compare the layered and resident paths separately. Small random inputs do not establish image quality.

## Full model

Use the same Metal-capable test target with the regular application projection. Set `D_TEST_TURBO_WEIGHTS` to the verified source directory, `D_TEST_TURBO_OUTPUT` to a new private writable directory without symbolic links, and `D_TEST_TURBO_PROMPT` to the input text. The `realGeneration` test selects layered execution under a 12 GiB budget, with a 512 × 512 output, nine steps, guidance 0 and seed 42. It prints the duration, MLX peak and artifact name. Keep process memory measurements separate.

The first complete layered run took 2,264.59 seconds on the 16 GiB Mac with weights on external storage. MLX peak was 2,106,037,570 bytes. The resident path did not fit the budget. See [the model test record](../../docs/tasks/D-MODELS-01.md) for the exact revision, inputs, artifacts, signed QA checks and remaining gaps.
