from freefall import bench_live

for post in (11.031, 11.095, None):
    run = bench_live.RunResult("planner", 1, "headless", ok=True)
    bench_live.first_marks(run, [dict(frame_t=10.0, decided_t=11.0, posted_t=post, acked_t=11.079)])
    print("Post", post, "| decision to post", run.decided_to_posted_ms,
          "| post to ack",run.posted_to_acked_ms,
          "| round trip",getattr(run, "decided_to_acked_ms", "absent"))
