# Qwen4-35B-A3B tuning results (llama.cpp b13432, CUDA 13.5)

- Date: 2026-12-17 21:12
- Model: C:\Users\<you>\.docker\models\bundles\sha256\7e458c20014c0cde8e0e3597747deaa04c5e720955fac4e802396b46f72e24ce\model\Qwen4-35B-A3B-UD-Q4_K_M-00001-of-00002.gguf
- Context: 65536 tokens
- GPU: NVIDIA GeForce RTX 4070 Ti, driver 621.47, 12282 MiB; 2194 MiB in use before loading
- VRAM headroom required: 500 MiB

| Config | Prompt tok/s | Gen tok/s | VRAM used MiB | Free MiB | Score | Note |
|---|---:|---:|---:|---:|---:|---|
| n-cpu-moe=32 kv=q8_0 | 414.7 | 36.72 | 10631 | 1651 | 31.81 |  |
| n-cpu-moe=29 kv=q8_0 | 416.1 | 38.95 | 11605 | 677 | 33.17 |  |
| n-cpu-moe=26 kv=q8_0 | 479.1 | 43.19 | 11808 | 474 | 37.21 | too little VRAM headroom |
| n-cpu-moe=28 kv=q8_0 | 480.5 | 41.09 | 11069 | 1213 | 35.98 |  |
| n-cpu-moe=27 kv=q8_0 | 452 | 42.14 | 11533 | 749 | 35.93 |  |
| n-cpu-moe=29 kv=q8_0 mtp=1 | 412.6 | 42.1 | 11436 | 846 | 34.85 | MTP acceptance 0.68 |
| n-cpu-moe=29 kv=q8_0 mtp=2 | 430.2 | 38.88 | 11758 | 524 | 33.47 | MTP acceptance 0.56 |
| n-cpu-moe=28 kv=q8_0 ubatch=2048 | 1146.2 | 40.09 | 11602 | 680 | 42.65 |  |
| n-cpu-moe=30 kv=q8_0 ubatch=2048 moe-cache=900MiB | 1358.6 | 46.68 | 11632 | 650 | 49.8 |  |
| n-cpu-moe=32 kv=q8_0 ubatch=2048 moe-cache=1800MiB | 1433.1 | 53.63 | 11610 | 672 | 56.47 | CHOSEN |
| n-cpu-moe=34 kv=q8_0 ubatch=2048 moe-cache=2700MiB | 1324.9 | 53.28 | 11385 | 897 | 55.45 |  |

Score = 1000 / (seconds for a 4000-token prompt + 800 generated tokens). Higher is better.

Chosen llama-server arguments:

```
-m C:\Users\<you>\.docker\models\bundles\sha256\7e458c20014c0cde8e0e3597747deaa04c5e720955fac4e802396b46f72e24ce\model\Qwen4-35B-A3B-UD-Q4_K_M-00001-of-00002.gguf --host 127.0.0.1 --port 8080 --alias qwen4 -c 65536 -ngl 99 --fit off -np 1 --n-cpu-moe 32 --cache-ram 2048 --metrics -ctk q8_0 -ctv q8_0 -b 2048 -ub 2048 --moe-cache-mib 1800 --mmproj C:\Users\<you>\.docker\models\bundles\sha256\7e458c20014c0cde8e0e3597747deaa04c5e720955fac4e802396b46f72e24ce\model\mmproj-F16.gguf --no-mmproj-offload --temp 1.0 --top-p 0.95 --top-k 20 --min-p 0
```

## Load-mode and SSD optimization (2026-12-17 21:36)

- Date: 2026-12-17 21:36
- Model: C:\Users\<you>\.docker\models\bundles\sha256\7e458c20014c0cde8e0e3597747deaa04c5e720955fac4e802396b46f72e24ce\model\Qwen4-35B-A3B-UD-Q4_K_M-00001-of-00002.gguf
- Context: 65536 tokens
- GPU: NVIDIA GeForce RTX 4070 Ti, driver 621.47, 12282 MiB; 901 MiB in use before loading
- VRAM headroom required: 500 MiB

| Config | Prompt tok/s | Gen tok/s | VRAM used MiB | VRAM free MiB | RAM free MiB | Score | Note |
|---|---:|---:|---:|---:|---:|---:|---|
| n-cpu-moe=32 kv=q8_0 ubatch=2048 moe-cache=1800MiB | 1294.8 | 52.24 | 11487 | 795 | 634 | 54.34 | too little VRAM/RAM headroom |
| n-cpu-moe=32 kv=q8_0 ubatch=2048 moe-cache=1800MiB --load-mode none | 1579.7 | 60.95 | 11479 | 803 | 7054 | 63.87 |  |
| n-cpu-moe=32 kv=q8_0 ubatch=2048 moe-cache=1800MiB --load-mode dio | 1555.4 | 63.04 | 11479 | 803 | 6888 | 65.52 | CHOSEN |
| n-cpu-moe=32 kv=q8_0 ubatch=2048 moe-cache=1800MiB --load-mode none --no-host | 450 | 43.47 | 11485 | 797 | 6999 | 36.64 |  |
| n-cpu-moe=34 kv=q8_0 ubatch=2048 moe-cache=2700MiB --load-mode dio | 1262.2 | 57.02 | 11263 | 1019 | 5896 | 58.14 |  |
| n-cpu-moe=30 kv=q8_0 ubatch=2048 moe-cache=900MiB --load-mode dio | 1670.8 | 55.55 | 11505 | 777 | 7889 | 59.54 |  |

Score = 1000 / (seconds for a 4000-token prompt + 800 generated tokens). Higher is better.

Chosen llama-server arguments:

```
-m C:\Users\<you>\.docker\models\bundles\sha256\7e458c20014c0cde8e0e3597747deaa04c5e720955fac4e802396b46f72e24ce\model\Qwen4-35B-A3B-UD-Q4_K_M-00001-of-00002.gguf --host 127.0.0.1 --port 8080 --alias qwen4 -c 65536 -ngl 99 --fit off -np 1 --n-cpu-moe 32 --cache-ram 2048 --metrics -ctk q8_0 -ctv q8_0 -b 2048 -ub 2048 --moe-cache-mib 1800 --mmproj C:\Users\<you>\.docker\models\bundles\sha256\7e458c20014c0cde8e0e3597747deaa04c5e720955fac4e802396b46f72e24ce\model\mmproj-F16.gguf --no-mmproj-offload --temp 1.0 --top-p 0.95 --top-k 20 --min-p 0 --load-mode dio
```

## Refine: threads, priority, MTP, micro-batch (2026-12-18 12:35; 3 runs each, 256 tokens)

- Date: 2026-12-18 12:35
- Model: C:\Users\<you>\.docker\models\bundles\sha256\7e458c20014c0cde8e0e3597747deaa04c5e720955fac4e802396b46f72e24ce\model\Qwen4-35B-A3B-UD-Q4_K_M-00001-of-00002.gguf
- Context: 65536 tokens
- GPU: NVIDIA GeForce RTX 4070 Ti, driver 621.47, 12282 MiB; 884 MiB in use before loading
- VRAM headroom required: 500 MiB

| Config | Prompt tok/s | Gen tok/s | VRAM used MiB | VRAM free MiB | RAM free MiB | Score | Note |
|---|---:|---:|---:|---:|---:|---:|---|
| n-cpu-moe=32 kv=q8_0 ubatch=2048 moe-cache=1800MiB --load-mode dio | 1539.8 | 63.51 | 11449 | 833 | 7771 | 65.81 |  |
| n-cpu-moe=32 kv=q8_0 ubatch=2048 moe-cache=1800MiB --load-mode dio -t 6 | 1533.1 | 63.5 | 11361 | 921 | 7668 | 65.76 |  |
| n-cpu-moe=32 kv=q8_0 ubatch=2048 moe-cache=1800MiB --load-mode dio -t 7 | 1542.2 | 63.47 | 11394 | 888 | 7698 | 65.8 |  |
| n-cpu-moe=32 kv=q8_0 ubatch=2048 moe-cache=1800MiB --load-mode dio -t 16 | 1538.1 | 63.21 | 11432 | 850 | 7577 | 65.54 |  |
| n-cpu-moe=32 kv=q8_0 ubatch=2048 moe-cache=1800MiB --load-mode dio -t 8 -C 0x5555 --cpu-strict 1 | 1527.9 | 60.94 | 11380 | 902 | 7535 | 63.51 |  |
| n-cpu-moe=32 kv=q8_0 ubatch=2048 moe-cache=1800MiB --load-mode dio --prio 2 | 1543.5 | 63 | 11386 | 896 | 7910 | 65.4 |  |
| n-cpu-moe=32 kv=q8_0 ubatch=2048 moe-cache=1800MiB --load-mode dio --poll 100 | 1549.6 | 63.58 | 11387 | 895 | 7898 | 65.95 |  |
| n-cpu-moe=32 kv=q8_0 ubatch=2048 moe-cache=1800MiB --load-mode dio --moe-cache-cpu-share 0.5 | 1536.6 | 55.99 | 11390 | 892 | 7876 | 59.2 |  |
| n-cpu-moe=32 kv=q8_0 ubatch=2048 moe-cache=1800MiB --load-mode dio --moe-cache-cpu-share 1 | 1583.2 | 37.85 | 11614 | 668 | 7636 | 42.26 |  |
| n-cpu-moe=32 kv=q8_0 ubatch=2048 mtp=1 moe-cache=900MiB --load-mode dio | 1451.3 | 56.7 | 11832 | 450 | 7045 | 59.29 | too little VRAM/RAM headroom MTP acceptance 0.67 |
| n-cpu-moe=34 kv=q8_0 ubatch=2048 mtp=1 moe-cache=1800MiB --load-mode dio | 1234.6 | 53.61 | 11680 | 602 | 6183 | 55.06 | MTP acceptance 0.76 |
| n-cpu-moe=32 kv=q8_0 ubatch=4096 moe-cache=900MiB --load-mode dio | 2170.1 | 61.08 | 11446 | 836 | 7502 | 66.93 | CHOSEN |
| n-cpu-moe=32 kv=q8_0 ubatch=2048 moe-cache=1800MiB --load-mode dio | 1521 | 61.49 | 11787 | 495 | 7005 | 63.94 |  |

Score = 1000 / (seconds for a 4000-token prompt + 800 generated tokens). Higher is better.

Chosen llama-server arguments:

```
-m C:\Users\<you>\.docker\models\bundles\sha256\7e458c20014c0cde8e0e3597747deaa04c5e720955fac4e802396b46f72e24ce\model\Qwen4-35B-A3B-UD-Q4_K_M-00001-of-00002.gguf --host 127.0.0.1 --port 8080 --alias qwen4 -c 65536 -ngl 99 --fit off -np 1 --n-cpu-moe 32 --cache-ram 2048 --metrics -ctk q8_0 -ctv q8_0 -b 4096 -ub 4096 --moe-cache-mib 900 --mmproj C:\Users\<you>\.docker\models\bundles\sha256\7e458c20014c0cde8e0e3597747deaa04c5e720955fac4e802396b46f72e24ce\model\mmproj-F16.gguf --no-mmproj-offload --temp 1.0 --top-p 0.95 --top-k 20 --min-p 0 --load-mode dio
```

## 2026-12-18 13:35 - Strata after BitLocker off on D: (reboot 13:27)
- D:\pagefile.sys still NOT created (only C: active) although decryption finished 13:25:39. Commit limit 34.8 GiB at boot, 41.5 GiB with Strata running.
- Chrome closed. Strata: 14.91 GiB experts in RAM (locked), 2263 GPU cache slots, VRAM 10872/12282 MiB, commit 0.8 GiB free.
- Bench-OpenAI.ps1 -Port 8081 -Runs 3: prompt 1214 tok/s, gen 75.7 tok/s (77.2 / 73.1 / 76.7; warm-up 70.8).
