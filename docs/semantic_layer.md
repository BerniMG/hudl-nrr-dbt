# Semantic Layer, Unified Revenue & NRR

> Source-of-truth context for anyone (human **or** LLM) querying the Hudl unified
> revenue models. It describes what each model means, its grain, the business
> rules baked in, and how to write correct queries. For the NRR metric itself,
> read `nrr_definitions.md` alongside this file.

---

## 1. What this data is

We bill our enterprise customers in **Zuora** (subscriptions) and the acquired
company's customers in **Stripe** (transactions). These models unify the two
billing systems onto a single monthly grain and compute **Net Revenue Retention
(NRR)** per source and combined.

**The golden rule:** the two systems bill completely differently, so they are
only ever compared on one normalised grain, **recurring revenue per customer
per month, in USD (MRR)**. Everything downstream is built on that.

---



## 2. Lineage (data flow)

```
raw.zuora.zuora_subscriptions        ─► stg_zuora ─┐
                                                   ├─► int_unified_billing ─► fct_nrr
raw.stripe.stripe_transactions        ─► stg_stripe┘
```


| Layer        | Model                 | Grain                                         | Materialisation |
| ------------ | --------------------- | --------------------------------------------- | --------------- |
| Staging      | `stg_zuora`           | 1 row per rate-plan-charge version            | view            |
| Staging      | `stg_stripe`          | 1 row per invoice line item                   | view            |
| Intermediate | `int_unified_billing` | 1 row per customer × source × month (MRR > 0) | ephemeral       |
| Mart         | `fct_nrr`             | 1 row per month × source_system               | table           |


**For most business questions, query** `fct_nrr`**.** Use `int_unified_billing` for
per-customer revenue detail. Use the staging models only for raw-charge debugging.

---



## 3. Key dimensions & conventions

- `source_system`: `'zuora'` (Hudl enterprise), `'stripe'` (acquired
company), or `'combined'` (the unified post-acquisition total). **For
company-wide questions, filter** `source_system = 'combined'`**.** Never sum
`zuora` + `stripe` + `combined` together, `combined` already contains the
other two; doing so double-counts.
- `billing_month`: a `date` pinned to the **first of the month**. Always
filter/group on this, not on raw timestamps.
- **Currency**: every monetary column is **USD**. Native EUR/GBP Stripe charges
are converted with static rates: **EUR→USD 1.08, GBP→USD 1.27** (held constant
for reproducibility; in production these come from a daily rates feed).
- **Money columns are MRR (monthly), not annual.** Multiply by 12 for ARR.
- **Ratios** (`net_revenue_retention`, `gross_revenue_retention`) are decimals:
`1.05` = 105%. They are `NULL` when there is no starting base.
- **Customer identity**: `customer_key` is a surrogate hashed from
`source_system + customer_id`, unique across both systems. The two customer
bases are disjoint (recent acquisition, no overlap).

---



## 4. Model reference



### 4.1 `fct_nrr`, Net Revenue Retention (primary metric model)

One row per `billing_month` × `source_system`. The revenue bridge:
`starting_mrr + expansion_mrr − contraction_mrr − churned_mrr = cohort_ending_mrr`.


| Column                                        | Type    | Meaning                                                            |
| --------------------------------------------- | ------- | ------------------------------------------------------------------ |
| `nrr_key`                                     | string  | Surrogate PK (billing_month + source_system).                      |
| `billing_month`                               | date    | First of the reporting month.                                      |
| `source_system`                               | string  | `zuora` / `stripe` / `combined`.                                   |
| `starting_mrr`                                | numeric | MRR of the cohort active in the prior period (NRR denominator).    |
| `expansion_mrr`                               | numeric | MRR gained from existing customers growing.                        |
| `contraction_mrr`                             | numeric | MRR lost from existing customers shrinking but not churning.       |
| `churned_mrr`                                 | numeric | MRR lost from customers dropping to zero.                          |
| `cohort_ending_mrr`                           | numeric | Ending MRR of the starting cohort (NRR numerator).                 |
| `new_mrr`                                     | numeric | MRR from new customers. **Excluded from NRR.**                     |
| `total_ending_mrr`                            | numeric | All MRR this month incl. new business (cohort_ending + new).       |
| `net_revenue_retention`                       | numeric | `cohort_ending_mrr / starting_mrr`. Decimal; NULL if no base.      |
| `gross_revenue_retention`                     | numeric | NRR without expansion; ≤ 1.0; NULL if no base.                     |
| `existing_customers_bop`                      | int     | Customers at beginning of period = the NRR cohort (prior_mrr > 0). |
| `churned_customers`                           | int     | Existing-BOP customers who dropped to zero MRR this period.        |
| `new_customers`                               | int     | Customers acquired this period. Excluded from NRR.                 |
| `total_customers_eop`                         | int     | Active customers at end of period = existing − churned + new.      |
| `expanded_customers` / `contracted_customers` | int     | Supporting detail; do not change the customer-count bridge.        |




### 4.2 `int_unified_billing`, unified MRR per customer per month

One row per `customer_key` × `source_system` × `billing_month`, **only where
MRR > 0**. This is the bridge between the two billing models. Columns:
`customer_key`, `source_system`, `customer_id`, `customer_name`,
`billing_month`, `mrr` (USD).

Use this model to answer "which customers", "revenue by customer", "top
accounts", etc. Note: months with zero revenue are absent here; the zero-filled
grid used to detect churn lives inside `fct_nrr`.

### 4.3 `stg_zuora`, cleaned Zuora charge versions

One row per rate-plan-charge version. Recurring amounts normalised to monthly
(`mrr`); `is_recurring_revenue` flags Recurring (vs one-time) charges; the
`effective_start_date`/`effective_end_date` window (end exclusive, null = active)
governs which months a charge earns. `subscription_status` is informational only.

### 4.4 `stg_stripe`, cleaned Stripe invoice line items

One row per invoice line item , and a customer can have several in a month (plan,
add-ons, plus one-off lines for setup fees / overages). `net_amount_usd` =
(amount − refund) in cents → dollars → USD. Recurrence comes from the line's
`price_type` (`recurring` vs `one_time`), so `is_recurring_revenue` = paid
**and** recurring (one-off lines and failed payments are excluded). `billing_month`
derives from the line's `period_start`. Recurring lines (with a billing period)
are the Stripe analogue of Zuora's rate-plan charges with effective dates.

---



## 5. Business rules an LLM must respect

1. **Company-wide =** `source_system = 'combined'`**.** Do not add the three sources.
2. **NRR/GRR are decimals.** Render `1.03` as "103%".
3. **MRR is monthly.** For ARR, multiply by 12.
4. **Exclude one-time charges** from any "recurring revenue" question, they are
  already excluded in the models, so just use `mrr` / `fct_nrr`.
5. **The first month of history has NULL NRR** (no prior base), exclude it from
  averages of NRR.
6. **New business is not retention.** "How did our existing customers do?" → NRR
  columns. "How much did new customers add?" → `new_mrr` / `new_customers`.
7. **Don't average the ratio of ratios.** For a multi-month NRR, prefer
  `sum(cohort_ending_mrr) / sum(starting_mrr)` over averaging
   `net_revenue_retention`, unless an unweighted mean is explicitly wanted.

---



## 6. Example questions → SQL

**Q: "What was company-wide NRR last month?"**

```sql
select billing_month, net_revenue_retention
from fct_nrr
where source_system = 'combined'
order by billing_month desc
limit 1;
```

**Q: "Compare NRR of the acquired (Stripe) business vs Hudl (Zuora) over time."**

```sql
select billing_month, source_system, net_revenue_retention
from fct_nrr
where source_system in ('zuora', 'stripe')
order by billing_month, source_system;
```

**Q: "How much MRR did we lose to churn vs contraction in 2025?"**

```sql
select sum(churned_mrr) as churn, sum(contraction_mrr) as contraction
from fct_nrr
where source_system = 'combined'
  and billing_month between date '2025-01-01' and date '2025-12-01';
```

**Q: "Blended NRR for the last 6 months (revenue-weighted)."**

```sql
select sum(cohort_ending_mrr) / nullif(sum(starting_mrr), 0) as nrr_6mo
from fct_nrr
where source_system = 'combined'
  and billing_month >= date '2026-01-01';
```

**Q: "Which customers churned in November 2025?"** (Summit Athletics cancels here)

```sql
-- customers present in October but not in November, per source
with oct as (
    select customer_key, customer_name, source_system, mrr
    from int_unified_billing where billing_month = date '2025-10-01'
),
nov as (
    select customer_key from int_unified_billing where billing_month = date '2025-11-01'
)
select oct.source_system, oct.customer_name, oct.mrr as lost_mrr
from oct
left join nov using (customer_key)
where nov.customer_key is null;
```

**Q: "Top 10 customers by current MRR (combined)."**

```sql
select source_system, customer_name, mrr
from int_unified_billing
where billing_month = (select max(billing_month) from int_unified_billing)
order by mrr desc
limit 10;
```

