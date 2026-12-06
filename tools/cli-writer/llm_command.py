import argparse
import json
import os
import re
import sys
from pathlib import Path
from typing import Any, Dict, Optional

import requests
from dotenv import load_dotenv

try:  # pragma: no cover - import guarded for clearer error messaging
    from openai import OpenAI
    from openai import OpenAIError
except ImportError as exc:  # pragma: no cover
    raise ImportError(
        "The 'openai' package is required to run cli_writer. Install it with 'pip install openai'."
    ) from exc


DEFAULT_PROVIDER = "deepseek"
DEFAULT_DEEPSEEK_MODEL = "deepseek-chat"
DEFAULT_OPENROUTER_MODEL = "deepseek/deepseek-chat-v3-0324:free"


class CLIWriterError(Exception):
    """Base error for CLI writer failures."""


class ConfigurationError(CLIWriterError):
    """Raised when required configuration is missing."""


class ProviderExecutionError(CLIWriterError):
    """Raised when a provider call fails."""


class ResponseParseError(CLIWriterError):
    """Raised when the model response cannot be parsed."""


def load_environment() -> None:
    """Load .env values from the script directory plus the current working directory."""
    script_dir = Path(__file__).resolve().parent
    load_dotenv(script_dir / ".env", override=False)
    load_dotenv(override=False)  # allow overrides from cwd or parent shells


def ensure_env(key: str) -> str:
    value = os.getenv(key)
    if value:
        return value
    raise ConfigurationError(f"Missing required environment variable: {key}")


def safe_json_extract(text: str) -> Dict[str, Any]:
    decoder = json.JSONDecoder()

    def parse_candidate(candidate: str) -> Optional[Dict[str, Any]]:
        try:
            parsed = json.loads(candidate)
        except json.JSONDecodeError:
            try:
                parsed, _ = decoder.raw_decode(candidate)
            except json.JSONDecodeError:
                return None
        if isinstance(parsed, dict):
            return parsed
        return None

    fenced_pattern = re.compile(r"```(?:json)?\s*(\{.*?\})\s*```", re.IGNORECASE | re.DOTALL)
    object_pattern = re.compile(r"\{.*?\}", re.DOTALL)

    for match in fenced_pattern.finditer(text):
        candidate = parse_candidate(match.group(1))
        if candidate is not None:
            return candidate

    for match in object_pattern.finditer(text):
        candidate = parse_candidate(match.group(0))
        if candidate is not None:
            return candidate

    for index, char in enumerate(text):
        if char != "{":
            continue
        try:
            obj, _ = decoder.raw_decode(text[index:])
        except json.JSONDecodeError:
            continue
        if isinstance(obj, dict):
            return obj
    raise ResponseParseError("No JSON object found in model output")


def parse_command_from_text(text: str) -> str:
    text = (text or "").strip()
    if not text:
        raise ResponseParseError("Model returned empty content")
    try:
        payload = json.loads(text)
    except json.JSONDecodeError:
        payload = safe_json_extract(text)
    if not isinstance(payload, dict):
        raise ResponseParseError("Model response must be a JSON object")
    command = payload.get("command")
    if not isinstance(command, str) or not command.strip():
        raise ResponseParseError("Model response missing 'command' string")
    return command.strip()


def get_inference_deepseek(goal: str, *, model: str, base_url: str) -> str:
    api_key = ensure_env("OPENAI_API_KEY")
    client = OpenAI(api_key=api_key, base_url=base_url)
    try:
        response = client.chat.completions.create(
            model=model,
            messages=[
                {
                    "role": "system",
                    "content": (
                        "Return a JSON object (only the JSON) in the format "
                        "{'command': '...'} containing the shell command required "
                        f"to satisfy the user's goal: {goal}. The user is on a Linux system."
                    ),
                }
            ],
        )
    except OpenAIError as exc:
        raise ProviderExecutionError(f"DeepSeek request failed: {exc}") from exc
    choices = getattr(response, "choices", None)
    if not choices:
        raise ResponseParseError("DeepSeek response contained no choices")
    message = getattr(choices[0], "message", None)
    content = getattr(message, "content", None) if message else None
    return parse_command_from_text(content)


def get_inference_openrouter(goal: str, *, model: str, timeout: float) -> str:
    token = os.getenv("OPENROUTER_API_KEY") or os.getenv("OPENROUTER_DEEPSEEK_V3_0324")
    if not token:
        raise ConfigurationError("Missing OPENROUTER_API_KEY or OPENROUTER_DEEPSEEK_V3_0324")
    payload = {
        "model": model,
        "messages": [
            {
                "role": "system",
                "content": (
                    "Return a JSON object (only the JSON) in the format {'command': '...'} "
                    f"containing the shell command required to satisfy the user's goal: {goal}. "
                    "The user is on a Linux system, specifically Arch Linux."
                ),
            }
        ],
    }
    try:
        response = requests.post(
            "https://openrouter.ai/api/v1/chat/completions",
            headers={
                "Authorization": f"Bearer {token}",
                "Content-Type": "application/json",
            },
            json=payload,
            timeout=timeout,
        )
        response.raise_for_status()
    except requests.exceptions.RequestException as exc:
        raise ProviderExecutionError(f"OpenRouter request failed: {exc}") from exc
    try:
        data = response.json()
    except ValueError as exc:
        raise ResponseParseError("OpenRouter returned invalid JSON") from exc
    choices = data.get("choices") if isinstance(data, dict) else None
    if not choices:
        raise ResponseParseError("OpenRouter response contained no choices")
    message = choices[0].get("message") if isinstance(choices[0], dict) else None
    content = message.get("content") if isinstance(message, dict) else None
    return parse_command_from_text(content)


def run_provider(provider: str, goal: str, *, timeout: float) -> str:
    provider = provider.lower()
    if provider == "deepseek":
        base_url = os.getenv("DEEPSEEK_BASE_URL", "https://api.deepseek.com")
        model = os.getenv("DEEPSEEK_MODEL", DEFAULT_DEEPSEEK_MODEL)
        return get_inference_deepseek(goal, model=model, base_url=base_url)
    if provider == "openrouter":
        model = os.getenv("OPENROUTER_MODEL", DEFAULT_OPENROUTER_MODEL)
        return get_inference_openrouter(goal, model=model, timeout=timeout)
    raise ConfigurationError(f"Unknown provider '{provider}'. Supported: deepseek, openrouter")


def parse_args(argv: Any = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Infer shell commands with language models.")
    parser.add_argument(
        "goal",
        nargs="?",
        help="User goal. If omitted, the goal is read from stdin.",
    )
    parser.add_argument(
        "-p",
        "--provider",
        choices=["deepseek", "openrouter"],
        help="Provider to use (default: deepseek or CLI_WRITER_PROVIDER env)",
    )
    parser.add_argument(
        "-t",
        "--timeout",
        type=float,
        default=30.0,
        help="Timeout in seconds for network requests (default: 30)",
    )
    return parser.parse_args(argv)


def main(argv: Any = None) -> int:
    load_environment()
    args = parse_args(argv)
    goal = args.goal or sys.stdin.read().strip()
    if not goal:
        print("cli-writer error: no goal provided via argument or stdin", file=sys.stderr)
        return 64
    provider = args.provider or os.getenv("CLI_WRITER_PROVIDER", DEFAULT_PROVIDER)
    try:
        command = run_provider(provider, goal, timeout=args.timeout)
    except CLIWriterError as exc:
        print(f"cli-writer error: {exc}", file=sys.stderr)
        return 1
    print(command)
    return 0


if __name__ == "__main__":  # pragma: no cover
    sys.exit(main())
