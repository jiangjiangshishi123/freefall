# Checking a single voice request with the Mandarin pause policy

The two changes were proposed independently in [Freefall #3226](https://github.com/walidboulanouar/freefall/pull/3226) and [#1047](https://github.com/walidboulanouar/freefall/pull/1047). This replay also uses the optional WAV channel selector in [#3223](https://github.com/walidboulanouar/freefall/pull/3223).

One synthetic recording asks “请读出标题，不要点击” (“Read the title, do not click”) with a 560 ms pause. A different request follows after 720 ms. The test chooses track 2 and inspects the WAV body produced by the transcription adapter using an in-memory mock HTTP transport. It also checks that the other track and next command stay out of that request.

Resolving just the assignment in the CLI as `brain.task_from_partial = not (once or pipe.final_only)` preserves the 60 existing tests but still drops the negation in this case. If both changes are picked up, let the single-utterance path use `make_voice_vad(rate, stt_language)` too. The [replay output](results.txt) shows the effect, including a single transcription call in both versions. This is synthetic segmentation and transport evidence. It does not measure the accuracy of a speech recognition model.

## Reproduce

Save the three Python files in this folder together. Run the comparison from the root of a Freefall checkout with the development dependencies installed at `.venv`. The comparison uses Git merge-tree, the three public PR commits and a temporary directory. It leaves the working tree untouched.

```sh
git fetch https://github.com/walidboulanouar/freefall.git refs/pull/1047/head refs/pull/3223/head refs/pull/3226/head
.venv/bin/python /path/to/voice-integration/compare.py
```
