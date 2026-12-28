def notice_context(answer):
    return {"resolver": answer.get("resolver") or "none"}

def render_notice(context):
    return f"Request resolved by {context['resolver']}"

def route_notice(context, notify):
    return notify(context["resolver"])
