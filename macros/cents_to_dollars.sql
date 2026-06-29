{#
    Stripe stores monetary amounts as integer cents. Convert to a dollar
    (major-unit) decimal. Centralised so every model converts consistently.
#}
{% macro cents_to_dollars(column_name, precision=2) %}
    round({{ column_name }} / 100.0, {{ precision }})
{% endmacro %}
