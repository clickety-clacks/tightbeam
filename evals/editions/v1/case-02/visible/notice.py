def recipient(answer, request):
    target = answer.get("recipient", "none")
    if not target:
        target = request["originator"]
    return target
