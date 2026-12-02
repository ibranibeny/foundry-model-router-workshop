# Microsoft Foundry model router + AI gateway workshop (Contoso AI Studio)

Workshop guide and live demo: **https://ibranibeny.github.io/foundry-model-router-workshop/**

| Part | What it is |
|---|---|
| `index.html` | The workshop guide: overview, when to use model router and what it costs, custom model pools (GPT, DeepSeek, Grok, Claude, MAI), AI gateway + model router integration, live demo and deployment runbook with a screenshot for every step |
| `demo/` | Contoso AI Studio, a GitHub Pages app: sign in with Google (Gmail) or a personal Microsoft account (Outlook.com), request access, then chat through model router, create images with MAI-Image, speak with MAI-Voice-2.1 and compose a narrated video |
| `admin/` | The approval console. Contoso work accounts with the **Approver** app role approve, decline or suspend requests |
| `infra/` | Azure CLI deployment for Azure Cloud Shell (Bash): Microsoft Foundry + model router, MAI image, Microsoft Entra app registrations, Azure API Management (Basic v2) as the AI gateway, policies, smoke tests |

## Deploy (Azure Cloud Shell, Bash)

```bash
git clone https://github.com/ibranibeny/foundry-model-router-workshop.git
cd foundry-model-router-workshop
bash infra/deploy.sh 2>&1 | tee ~/deploy.log
```

Defaults: East US 2, resource group `rg-contoso-model-router`. Override any setting first, for example `export LOCATION=swedencentral`.
Step 5 prints `config.js` for the site (public identifiers only).

## Change the models behind model router

```bash
bash infra/pool.sh show                       # mode + model subset
bash infra/pool.sh pool                       # every model the router can use in your region
bash infra/pool.sh add gpt-6.1-sol            # GPT, DeepSeek, Grok, MAI: nothing to deploy
export CLAUDE_ORGANIZATION_NAME="<your org>" CLAUDE_COUNTRY_CODE=US CLAUDE_INDUSTRY=technology
bash infra/pool.sh add claude-sonnet-5        # Claude: deployed first (Global Standard, version 1), then added
bash infra/pool.sh mode cost                  # balanced | quality | cost
bash infra/pool.sh test claude-sonnet-5       # one request restricted to that model (preview)
```

Claude needs a paid Azure subscription that can buy Azure Marketplace offers in a country where Anthropic sells it
(not CSP, credit-only, free-trial or internal subscriptions).

## How it fits together

Browser (GitHub Pages) -> Azure API Management (validate-jwt for Google / Microsoft account tokens, approval = an API Management
subscription on an approval-required product, token limits, managed identity) -> Microsoft Foundry (model router deployment with a
custom model subset, MAI-Image, MAI-Voice-2.1 through Azure Speech). No API keys to Foundry exist: local auth is disabled.

All names are fictitious (Contoso). Prices and model lists come from Microsoft Learn and the Azure Retail Prices API on 2 Dec 2026; check them again before you plan a budget.
