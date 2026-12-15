# Cost page: credits now live in the Snowflake dashboard dashboards/dq_cost.dash
# Co-authored with CoCo

import streamlit as st
from shared.helpers import sticky_header

# Set to the shared dashboard's URL once it is published (Snowsight: Share > Copy link)
COST_DASHBOARD_URL = ""


def page():
    sticky_header("Cost", "Credits used by profiling, AI recommendations, DQ runs and the app")
    st.markdown(
        "Cost reporting has moved to the **DQ Framework Cost** dashboard, with Project, Dataset "
        "and Date filters. It reads the `V_DQ_COST_*` views in the framework schema."
    )
    if COST_DASHBOARD_URL:
        st.link_button("Open cost dashboard", COST_DASHBOARD_URL, type="primary")
    else:
        st.info("The dashboard link isn't configured yet. Open `dashboards/dq_cost.dash` in the "
                "Workspace, or set COST_DASHBOARD_URL in pages/cost.py after sharing it.")
