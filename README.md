# Unified NRR (Zuora + Stripe), dbt project

A dbt project that unifies Hudl's **Zuora** subscriptions and the acquired
company's **Stripe** billing into one monthly recurring-revenue model and computes
**Net Revenue Retention (NRR)**. This README covers how to run it and what each
table contains. Metric definitions live in `[docs/](docs)`.

---

## How to run

**Prerequisites:** dbt (with an adapter for your warehouse, Snowflake / BigQuery /
DuckDB all work) and the `dbt deps` packages. Running is optional; the brief asks
for the logic, not a live run.

```bash
dbt deps          # install dbt_utils
dbt seed          # load the two CSV samples (seeds/) into the raw schema
dbt build         # run all models + their tests, in dependency order
dbt docs generate # (optional) browse lineage and column docs
```

`dbt build` materialises the models below and runs every test (uniqueness,
not-null, accepted-values, relationships, per-grain combination).

> Portability: the only non-standard function is `to_timestamp(<int epoch>)` in
> `stg_stripe` (Stripe stores `created` as a Unix epoch). Fine on Snowflake /
> BigQuery / DuckDB; on Postgres cast to a float first.

---



## Inputs, `seeds/` (samples of the raw source tables)


| File                      | Grain                                    | Notes                                                                                                   |
| ------------------------- | ---------------------------------------- | ------------------------------------------------------------------------------------------------------- |
| `zuora_subscriptions.csv` | one row per rate-plan-charge **version** | amounts in USD per billing period (Month/Annual); changes modelled as new versions with effective dates |
| `stripe_transactions.csv` | one row per **invoice line item**        | amounts in **cents**, mixed currency (USD/EUR/GBP); `price_type` = recurring / one_time                 |


These represent what an EL tool (Fivetran/Airbyte) would land in `raw`; the models
build on top of the source definitions in `models/sources.yml`.

---



## Tables produced (the dbt models)

Lineage: `sources → stg_zuora / stg_stripe → int_unified_billing → fct_nrr`


| Model                 | Layer                    | Grain                                   | What it does                                                                                                                                                                                                                               |
| --------------------- | ------------------------ | --------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `stg_zuora`           | staging (view)           | 1 row per charge version                | Normalises every charge to **monthly MRR** (annual ÷ 12); recurrence governed by the effective-date window.                                                                                                                                |
| `stg_stripe`          | staging (view)           | 1 row per invoice line item             | Cents → USD (FX-converted), net of refunds; flags `is_recurring_revenue` (paid **and** `price_type = 'recurring'`); derives `billing_month` from the line's period.                                                                        |
| `int_unified_billing` | intermediate (ephemeral) | 1 row per customer × source × **month** | The unification: explodes Zuora charges across active months, sums Stripe's recurring lines per month, unions both onto one grain. Columns: `customer_key`, `source_system`, `customer_id`, `customer_name`, `billing_month`, `mrr` (USD). |
| `fct_nrr`             | mart (table)             | 1 row per **month × source_system**     | The metric, see below.                                                                                                                                                                                                                     |




### `fct_nrr`, the output table

One row per `billing_month` × `source_system` (`zuora` / `stripe` / `combined`).
Each row is a period-over-period revenue bridge for the cohort active in the prior
period:

```
NRR = (starting_mrr + expansion − contraction − churn) / starting_mrr
```


| Column                                                                                   | Meaning                                                        |
| ---------------------------------------------------------------------------------------- | -------------------------------------------------------------- |
| `billing_month`, `source_system`                                                         | the grain (`combined` = Zuora + Stripe)                        |
| `starting_mrr`                                                                           | recurring revenue of the prior-period cohort (the denominator) |
| `expansion_mrr` / `contraction_mrr` / `churned_mrr`                                      | the movement components                                        |
| `cohort_ending_mrr`                                                                      | numerator = starting + expansion − contraction − churn         |
| `new_mrr`                                                                                | revenue from new customers (**reported, excluded from NRR**)   |
| `net_revenue_retention`                                                                  | the NRR ratio, decimal (`1.05` = 105%); NULL with no base      |
| `gross_revenue_retention`                                                                | NRR without expansion (≤ 1.0)                                  |
| `existing_customers_bop` / `churned_customers` / `new_customers` / `total_customers_eop` | parallel customer-count bridge (`bop − churned + new = eop`)   |


Built with CTEs, a dense customer×month spine, and a `lag()` window function to
compare each customer to the prior period.

---



## Querying it

For a company-wide number, use `source_system = 'combined'` (never sum
zuora + stripe + combined, the combined rows already contain the other two).
Ratios are decimals.

```sql
-- latest company-wide NRR
select billing_month, net_revenue_retention
from fct_nrr
where source_system = 'combined'
order by billing_month desc
limit 1;

-- acquired (Stripe) vs Hudl (Zuora) retention over time
select billing_month, source_system, net_revenue_retention
from fct_nrr
where source_system in ('zuora', 'stripe')
order by billing_month, source_system;
```

More question → SQL examples are in `[docs/semantic_layer.md](docs/semantic_layer.md)`.

---



## Definitions (context layer)

- `[docs/nrr_definitions.md](docs/nrr_definitions.md)`, the authoritative NRR
formula, components, GRR, grain/lookback, and edge cases.
- `[docs/semantic_layer.md](docs/semantic_layer.md)`, model/column catalog,
business rules, and natural-language → SQL examples (the source-of-truth for an
AI agent querying these tables).

