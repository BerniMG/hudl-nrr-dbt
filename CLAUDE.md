# CLAUDE.md

Operating guide for AI assistants working in this repository. Read this before
editing. For the deliverable overview (data, logic, context layers), see
[`README.md`](README.md).

## Context

A dbt project that unifies **Zuora** (Hudl enterprise subscriptions) and
**Stripe** (an acquired company's invoices/charges) into one view of recurring
revenue, then computes **Net Revenue Retention (NRR)** per source and combined.

The entire design rests on one idea: the two billing systems are only ever
compared on **one grain, recurring revenue per customer, per month, in USD
(MRR)**. Everything flows toward that:

```
raw.zuora.zuora_subscriptions  ─► stg_zuora  ─┐
                                              ├─► int_unified_billing ─► fct_nrr
raw.stripe.stripe_transactions ─► stg_stripe ─┘
```

`fct_nrr` is the primary output (grain: `billing_month` × `source_system`, where
`source_system` ∈ `zuora` / `stripe` / `combined`).

## Where the answers live

- **`docs/nrr_definitions.md`**, authoritative NRR formula, components, edge cases.
- **`docs/semantic_layer.md`**, model/column catalog, business rules, query examples.

If a question is about *what a metric means* or *how to query the data*, answer
from those two files, they are the source of truth. This file is the map for
*working in the code*.

## Critical correctness rules (do not violate)

1. **Zuora: effective dates govern recurrence, not status.** Never filter on
   `subscription_status = 'Active'`. A subscription that later cancels still
   earned revenue while it was live; the effective-date window stops it at the
   right month. Filtering on status erases churned customers' history.
2. **Stripe: recurrence comes from `price_type`, not from `subscription_id`.**
   A line item is recurring revenue only if it is `paid` **and**
   `price_type = 'recurring'`. One-off lines (setup fees, overages) and failed
   payments are excluded. `subscription_id` is just an FK; don't key off it.
3. **Company-wide = `source_system = 'combined'`.** The `combined` rows already
   contain zuora + stripe; never sum the three together (double-counting).

## Conventions (follow when editing models)

- **Layers:** `staging/` (views, 1:1 with source, light cleaning) →
  `intermediate/` (ephemeral, business logic) → `marts/` (tables). Never go
  raw → mart.
- **Naming:** `stg_`, `int_`, `fct_`/`dim_` prefixes. Models are written as CTEs
  ending in `select * from <final_cte>`.
- **Every model has a sibling `.yml`** with a description and tests, update it
  in the same change; don't leave a model undocumented.
- **Sources** live in `models/sources.yml`. Note: the Stripe seed is named
  `stripe_transactions` but its grain is **invoice line items**.
- **Money:** Stripe amounts are integer **cents** (use the `cents_to_dollars`
  macro); all reported figures are **USD**; all revenue is **MRR (monthly)**.
- **Retention ratios** are decimals (`1.05` = 105%), `NULL` when there is no
  starting base.

## Building

```bash
dbt deps          # install dbt_utils
dbt seed          # load the seed CSVs (samples of the raw tables)
dbt build         # run + test all models in DAG order
dbt docs generate # lineage + column docs
```

Running locally is optional. SQL portability: the only non-portable function is
`to_timestamp(<int epoch>)` in `stg_stripe` (works on Snowflake/BigQuery/DuckDB;
Postgres needs a float cast). Everything else is widely supported.

## When making changes

- Keep it simple, no overengineering. Match the style of surrounding models.
- If you change NRR logic, keep `docs/nrr_definitions.md` in sync and verify the
  two identities still hold:
  - revenue bridge: `starting + expansion − contraction − churn = cohort_ending`
  - count bridge: `existing_customers_bop − churned + new = total_customers_eop`
