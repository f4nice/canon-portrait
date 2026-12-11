"""Versioned English prompts, not a claim of arbitrary Chinese translation."""

PROMPT_REVISION = "portrait-style-en-v1"
CANDIDATES = [
    {"id": "natural", "label": "自然人像", "prompt": "a portrait photo with natural skin tones, realistic colors and balanced soft light"},
    {"id": "warm", "label": "暖调", "prompt": "a portrait photo with warm golden colors, warm skin tones and soft highlights"},
    {"id": "clean", "label": "清透", "prompt": "a bright airy portrait photo with clean cool colors and clear delicate highlights"},
    {"id": "moody", "label": "暗调氛围", "prompt": "a low key moody portrait photo with dark shadows, muted colors and subdued light"},
    {"id": "optimized", "label": "均衡明亮", "prompt": "a well exposed portrait photo with balanced contrast and vivid but realistic colors"},
]


def target_prompt(preset: str, supplied_english: str = "") -> tuple[str, list[str]]:
    if supplied_english.strip():
        text = supplied_english.strip()
        if not text.isascii():
            raise ValueError("英文目标描述需使用英文；中文情况说明会单独保留，不冒充模型翻译。")
        return text, ["本次使用你明确填写的英文目标描述。"]
    match = next(item for item in CANDIDATES if item["id"] == preset)
    return match["prompt"], ["CLIPtone 使用所选中文目标对应的固定英文提示词；未翻译自由中文说明。"]
