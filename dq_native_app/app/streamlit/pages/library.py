# Rule Library page: reusable rule templates, rule sets, usage and template sync
# Co-authored with CoCo

import json as json_lib
import streamlit as st
from shared.db import session, FQN
from shared.helpers import empty_state, sticky_header
from pages.reuse import call_library, load_rule_sets

SEVERITIES = ["CRITICAL", "HIGH", "MEDIUM", "LOW"]


@st.cache_data(ttl=60)
def load_templates():
    return session.sql(f"""
        SELECT t.TEMPLATE_ID, t.TEMPLATE_NAME, t.EXPECTATION_NAME, t.SEVERITY, t.DIMENSION, t.VERSION,
               t.COLUMN_TEMPLATE, t.KWARGS_TEMPLATE, t.RULE_DESCRIPTION,
               LISTAGG(DISTINCT s.RULE_SET_NAME, ', ') AS RULE_SETS,
               COUNT(DISTINCT r.RULE_CONFIG_ID) AS USED_BY,
               COUNT(DISTINCT IFF(r.TEMPLATE_VERSION < t.VERSION AND NOT COALESCE(r.IS_OVERRIDDEN, FALSE),
                                  r.RULE_CONFIG_ID, NULL)) AS OUT_OF_DATE
        FROM {FQN}.DQ_RULE_TEMPLATE t
        LEFT JOIN {FQN}.DQ_RULE_SET_MEMBER m ON m.TEMPLATE_ID = t.TEMPLATE_ID
        LEFT JOIN {FQN}.DQ_RULE_SET s ON s.RULE_SET_ID = m.RULE_SET_ID
        LEFT JOIN {FQN}.DQ_RULE_CONFIG r ON r.TEMPLATE_ID = t.TEMPLATE_ID
        WHERE t.IS_ACTIVE
        GROUP BY ALL
        ORDER BY t.TEMPLATE_ID
    """).to_pandas()


@st.cache_data(ttl=60)
def load_usage(template_id):
    return session.sql(
        f"SELECT d.PROJECT_NAME, d.DATASET_NAME, r.RULE_CONFIG_ID, r.COLUMN_NAME, r.SEVERITY, r.TEMPLATE_VERSION, "
        f"COALESCE(r.IS_OVERRIDDEN, FALSE) AS OVERRIDDEN "
        f"FROM {FQN}.DQ_RULE_CONFIG r JOIN {FQN}.DQ_DATASET d ON d.DATASET_ID = r.DATASET_ID "
        f"WHERE r.TEMPLATE_ID = ? ORDER BY 1, 2", params=[template_id]).to_pandas()


@st.cache_data(ttl=60)
def load_dataset_rules():
    return session.sql(
        f"SELECT r.RULE_CONFIG_ID, d.PROJECT_NAME, d.DATASET_NAME, r.EXPECTATION_NAME, r.COLUMN_NAME, r.SEVERITY "
        f"FROM {FQN}.DQ_RULE_CONFIG r JOIN {FQN}.DQ_DATASET d ON d.DATASET_ID = r.DATASET_ID "
        f"WHERE r.IS_ACTIVE AND r.TEMPLATE_ID IS NULL ORDER BY 2, 3, 1").to_pandas()


def _refresh():
    load_templates.clear()
    load_rule_sets.clear()
    load_dataset_rules.clear()
    load_usage.clear()


def page():
    sticky_header("Configuration &rsaquo; Rule Library", "Reusable rule templates and rule sets")
    tab_tpl, tab_new = st.tabs(["\U0001f4da  Templates & rule sets", "\u2795  Save rules as templates"])

    with tab_new:
        st.caption("Turn existing rules into templates. Column names and source tables become placeholders, "
                   "so the template can be applied to any dataset from the Rules page \u203a Reuse rules.")
        rules = load_dataset_rules()
        if rules.empty:
            empty_state("\u2699\ufe0f", "No unlinked rules", "Every active rule already comes from a template.")
        else:
            rules.insert(0, "SELECT", False)
            ed = st.data_editor(rules, hide_index=True, use_container_width=True, key="lib_rules",
                                disabled=[c for c in rules.columns if c != "SELECT"],
                                column_config={"SELECT": st.column_config.CheckboxColumn("Pick")})
            picked = [int(x) for x in ed.loc[ed["SELECT"], "RULE_CONFIG_ID"]]
            sets = load_rule_sets()
            c1, c2 = st.columns(2)
            with c1:
                set_name = st.selectbox("Add to rule set", ["\u2795 New rule set\u2026"] + list(sets["RULE_SET_NAME"]),
                                        key="lib_set")
            with c2:
                new_name = st.text_input("New rule set name", key="lib_new_set",
                                         disabled=set_name != "\u2795 New rule set\u2026")
            desc = st.text_input("Description (optional)", key="lib_desc")
            target = new_name.strip() if set_name == "\u2795 New rule set\u2026" else set_name
            if st.button(f"\U0001f4be  Save {len(picked)} rule(s) as templates", type="primary",
                         disabled=not picked or not target, key="lib_save"):
                out = call_library("SAVE_TEMPLATES", {"rule_config_ids": picked, "rule_set_name": target,
                                                      "description": desc or None})
                if out.get("status") == "SUCCESS":
                    st.success(f"Saved {len(out['templates'])} template(s) to \u201c{target}\u201d. "
                               "The original rules are now linked to them.")
                    _refresh()
                else:
                    st.error(f"Save failed: {out.get('error') or out}")

    with tab_tpl:
        tpl = load_templates()
        if tpl.empty:
            empty_state("\U0001f4da", "No templates yet", "Use \u2018Save rules as templates\u2019 to create some.")
            return
        st.dataframe(tpl[["TEMPLATE_ID", "TEMPLATE_NAME", "RULE_SETS", "SEVERITY", "VERSION", "USED_BY", "OUT_OF_DATE"]],
                     hide_index=True, use_container_width=True,
                     column_config={"USED_BY": "Used by (rules)", "OUT_OF_DATE": "Not yet synced"})
        opts = {f"#{r.TEMPLATE_ID} \u00b7 {r.TEMPLATE_NAME}": r for r in tpl.itertuples()}
        t = opts[st.selectbox("Template", list(opts), key="lib_tpl")]
        meta = json_lib.loads(t.KWARGS_TEMPLATE)

        c1, c2 = st.columns([1, 2])
        with c1:
            sev = st.selectbox("Severity", SEVERITIES,
                               index=SEVERITIES.index(t.SEVERITY) if t.SEVERITY in SEVERITIES else 2,
                               key=f"lib_sev_{t.TEMPLATE_ID}")
            col_label = t.COLUMN_TEMPLATE or "\u2014"
            st.caption(f"Column: `{col_label}` \u00b7 version {t.VERSION}")
        with c2:
            kw_txt = st.text_area("Config template (JSON)", json_lib.dumps(meta.get("kwargs"), indent=2), height=180,
                                  key=f"lib_kw_{t.TEMPLATE_ID}",
                                  help="{{COL:X}} = column mapped per dataset; {{SOURCE_*}} / {{RECON_*}} = "
                                       "resolved from the dataset's matching CORE table.")
        b1, b2, _ = st.columns([1.4, 1, 3])
        with b1:
            if st.button("\U0001f4be  Save & sync linked rules", type="primary", key=f"lib_upd_{t.TEMPLATE_ID}"):
                try:
                    kw_new = json_lib.loads(kw_txt)
                except ValueError as e:
                    st.error(f"Config is not valid JSON: {e}")
                    kw_new = None
                if kw_new is not None:
                    out = call_library("UPDATE_TEMPLATE", {"template_id": int(t.TEMPLATE_ID), "severity": sev,
                                                           "kwargs_template": kw_new})
                    _show_sync(out)
        with b2:
            if st.button("\U0001f504  Sync only", key=f"lib_sync_{t.TEMPLATE_ID}"):
                _show_sync(call_library("SYNC", {"template_id": int(t.TEMPLATE_ID)}))

        st.markdown("**Where it's used**")
        use = load_usage(int(t.TEMPLATE_ID))
        if use.empty:
            st.caption("Not applied to any dataset yet.")
        else:
            st.dataframe(use, hide_index=True, use_container_width=True)


def _show_sync(out):
    if out.get("status") != "SUCCESS":
        st.error(f"Sync failed: {out.get('error') or out}")
        return
    rows = out.get("rules") or []
    upd = sum(1 for r in rows if r["status"] == "UPDATED")
    st.success(f"Template v{out['version']}: {upd} linked rule(s) updated.")
    for r in rows:
        if r["status"] != "UPDATED":
            st.warning(f"Rule {r['rule_config_id']} {r['status'].lower()}: {r.get('reason')}")
    _refresh()
