# December 21, 2026 pricing audit · 0.2.22

The catalog adds four standard API rates per million tokens. USD estimates use the existing 7 CNY per USD conversion.

| Model and source | Currency | Uncached input | Cache read | Output |
| --- | --- | ---: | ---: | ---: |
| [MiniMax M4](https://platform.minimax.io/docs/pricing/overview) | USD | 0.80 | 0.05 | 3.10 |
| [MiniMax M3.1 Flash](https://platform.minimax.io/docs/pricing/overview) | USD | 0.15 | 0.015 | 0.60 |
| [Step 5](https://platform.stepfun.com/docs/zh/guides/pricing/details) | CNY | 7 | 0.70 | 20 |
| [Kimi K3.1 Pro](https://www.kimi.ai/zh-hans/resources/kimi-k3-1-pro-pricing) | USD | 2 | 0.20 | 10 |

Kimi lists USD 2 and 4 for five-minute and one-hour cache writes. Step and MiniMax use normal input rates for the catalog's write fields. Qoder counts cached input within total input. The observed samples had no cache creation. If present, the estimate treats writes as part of input at the short-duration rate.

The 12 named Qoder selections in `qoder_models` use their exact catalog IDs. In particular, `dfmodel` resolves to `deepseek-flash`. Versionless aliases and unknown versions use the current family mapping when no exact model is available. Historical costs for moving aliases such as `qmodel_latest` are estimates because the underlying version can change. Explicit selections take precedence over the older `auto` response placeholder. Routing selections and unknown families are excluded.

Rechecked current standard text prices against [OpenAI](https://developers.openai.com/api/docs/pricing), [Anthropic](https://platform.claude.com/docs/en/about-claude/pricing), [Google](https://aistudio.google.com/docs/pricing), [Qwen](https://help.aliyun.com/zh/model-studio/model-pricing), [GLM](https://docs.bigmodel.cn/cn/guide/start/pricing) and [DeepSeek](https://api-docs.deepseek.com/quick_start/pricing/). The [earlier audit's model scope](pricing-2026-12-21.md) is unchanged. No existing rates, schedules or historical segments changed. Private discounts, Qwen console cache rates, subscriptions and non-text services were outside this check.
