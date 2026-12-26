"""An offline explanation of model selection, with no configuration values."""

from __future__ import annotations

import os
from collections.abc import Iterable

from .config import base_url_env, split_spec

JOBS = ("provider", "decider", "stt", "stt_language", "live_provider", "grounder", "pointer")


# The four adapters that pass the selected vendor directly to Config.base_url.
# Avoid deriving any output label from an arbitrary provider string.
COMPATIBLE = frozenset({"ollama", "lmstudio", "vllm", "openai-compatible"})


class ConfigSources:
    """Collect only fixed source labels, separately from Config and its log schema."""

    def __init__(self) -> None:
        self.files: list[str] = []
        self.explicit = False
        self.url_files: dict[str, str] = {}
        self.steps: dict[str, list[str]] = {job: [] for job in JOBS}

    def file(self, label: str, applied: set[str] | None, tables: dict | None = None) -> None:
        if label == "--config":
            self.explicit = True
        self.files.append(f"{label}: {'absent or not a file' if applied is None else 'loaded'}")
        if applied is not None:
            self.record(applied, label)
        # Read keys only, after load_config has filtered and validated the file.
        for key, table in (tables or {}).items():
            if key.replace("-", "_") == "base_urls":
                for vendor in COMPATIBLE.intersection(table):
                    self.url_files[vendor] = label

    def planner_url(self, provider: str) -> None:
        vendor, _ = split_spec(provider)
        if vendor not in COMPATIBLE:
            return
        env = base_url_env(vendor)
        chain: list[str] = []
        self.steps["planner base URL"] = chain
        if vendor in self.url_files:
            chain.append(self.url_files[vendor])
        if os.environ.get(env):
            chain.append(env)

    def record(self, names: Iterable[str], source: str) -> None:
        for job in names:
            if job not in self.steps:
                continue
            label = "--" + job.replace("_", "-") if source == "flag" else source
            chain = self.steps[job]
            if not chain or chain[-1] != label:
                chain.append(label)

    def report(self) -> str:
        lines = [
            "Model settings for this terminal (offline, values hidden).",
            "A running brain or the Mac app can use different settings.",
            *self.files,
        ]
        for job, chain in self.steps.items():
            selected = chain[-1] if chain else "built-in default"
            previous = f" (overrides {', '.join(reversed(chain[:-1]))})" if len(chain) > 1 else ""
            lines.append(f"{job}: {selected}{previous}")
        if not self.steps["provider"]:
            where = "the --config file" if self.explicit else "~/.config/freefall/config.toml"
            lines.append(f'To choose a planner, set provider = "vendor:model" at the top level of {where}.')
        if self.steps["provider"] and self.steps["provider"][-1] == "FREEFALL_PROVIDER":
            lines.append("To use a file's model, unset FREEFALL_PROVIDER in the environment that starts the brain.")
        return "\n".join(lines)
