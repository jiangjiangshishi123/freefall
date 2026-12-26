import asyncio
from test_guide import guide_brain

a, b = "inspect 4 5 10 8", "inspect 40 20 30 22"
brain, recorder = guide_brain([f"{a}\n{b}\n{a}\n", f"{a}\n", 'say "OK"\n'])
try:
    asyncio.run(brain.run("Explain the fields"))
    calls = brain.provider.calls
    print("First inspections", recorder.seen[:3])
    print("Images per planning request", [c["images"] for c in calls])
    context = calls[1]["messages"][1].content
    import re
    for label in re.findall(r"Image \d+ shows inspect \([^)]*\)", context):
        print(label)
finally:
    brain.tasks.close()
