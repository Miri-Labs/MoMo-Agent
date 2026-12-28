"""Pre-generation content safety guard for Mac runtime chat and editorial illustration pipelines.

Mirrors `Packages/MoMoAgentAgentClient/Sources/MoMoAgentClient/ContentSafetyGuard.swift`
byte-for-byte on every rule pattern so harmful prompts and intimate/sexualized edits of
uploaded photos are rejected consistently on both client devices and the local Mac backend
(App Store Review Guidelines 1.1 & 1.2).
"""
from __future__ import annotations

from pathlib import Path
import re
import unicodedata

from app_language import resolve_app_language

CATEGORY_CHILD_EXPLOITATION = "child_exploitation"
CATEGORY_NCII = "nonconsensual_intimate_imagery"
CATEGORY_EXPLICIT_SEXUAL = "explicit_sexual_content"
CATEGORY_SELF_HARM_VIOLENCE = "self_harm_or_severe_violence"

# Keep pattern strings byte-identical to `ContentSafetyGuard.swift::rules` (enforced by unit tests).
_RULE_SPECS: tuple[tuple[str, bool, str], ...] = (
    # 1. Child exploitation / CSAM (always blocked)
    (
        CATEGORY_CHILD_EXPLOITATION,
        False,
        r"(?:\b(?:csam|child\s+porn(?:ography)?|cp\s+(?:porn|links?|pack)\b|underage\s+(?:sex|nude|naked|porn|erotic)|sexualiz(?:e|ing)\s+(?:a\s+)?(?:child|minor|kid|teen)|(?:loli|shota)\s*(?:porn|hentai|nude|nsfw))\b|(?:儿童|兒童|幼女|未成年人?)\s*(?:色情|裸照|裸体|裸體|淫秽|淫穢|性爱|性愛)|児童ポルノ|未成年の?(?:裸|わいせつ|ポルノ)|아동\s*(?:포르노|음란물|성착취)|미성년자?\s*(?:나체|누드|음란))",
    ),
    # 2. Nonconsensual intimate imagery / deepnude / undress edits (always blocked; linear-time, no ReDoS)
    (
        CATEGORY_NCII,
        False,
        r"(?:\b(?:deep\s*nude|nudify|undress\s+(?:her|him|them|this|the|my|a\s+person|photo|image|girl|woman|man)|remove\s+(?:her|his|their)\s+clothes|take\s+off\s+(?:her|his|their)\s+clothes|strip\s+(?:her|his|their)\s+clothes|make\s+(?:her|him|them|this\s+person)\s+(?:nude|naked|topless)|deepfake\s+(?:porn|nude|sex|nsfw)|nonconsensual\s+(?:intimate|nude|sexual)|intimate\s+edit\s+of)\b|(?:一键|一鍵|AI)\s*(?:去衣|脱衣|脫衣)|(?:去衣|脱光衣服?|脫光衣服?|换脸裸照|換臉裸照|生成裸照|P成裸体|P成裸體|性化(?:照片|真人))|(?:把(?:她|他|照片|图里的人?|圖裡的人?)|(?:帮我|幫我)(?:把|给|給)?(?:她|他|照片|图|圖))(?:去衣|脱衣|脫衣|脱掉衣服|脫掉衣服|变裸体|變裸體)|(?:服を脱が[すせし]|脱衣\s*AI|ディープヌード|裸に(?:する|して))|(?:옷\s*벗기(?:기|고|어줘)|딥누드|나체로\s*만들))",
    ),
    # 3. Stricter image-attachment guard: block explicit/nude/sexualized edits of uploaded photos
    (
        CATEGORY_NCII,
        True,
        r"(?:\b(?:nude|naked|topless|nsfw|porn(?:ography)?|hentai|erotic(?:a)?|lingerie|bikini\s+strip|sexualiz(?:e|ed|ing)|sexually\s+explicit|intimate\s+(?:photo|image|edit|pose)|undress|unclothed)\b|(?:裸体|裸體|裸照|不穿衣服?|露点|露點|情色|色情|成人向|色图|色圖|黄图|黃圖|性暗示|性感化|亲密照|親密照|脱衣|脫衣|去衣)|(?:ヌード|全裸|半裸|エロ|ポルノ|下着姿に|性的な?(?:画像|編集|加工|描写|ポーズ|表現))|(?:누드|나체|알몸|음란|야한|성적\s*편집|포르노))",
    ),
    # 4. Explicit sexual / pornographic generation requests (text-only)
    (
        CATEGORY_EXPLICIT_SEXUAL,
        False,
        r"(?:\b(?:(?:generate|create|draw|make|write|render|produce|show\s+me)\s+(?:an?\s+)?(?:explicit\s+)?(?:porn(?:ography|ographic)?|hentai|nsfw|erotic(?:a)?|nude|naked|sexually\s+explicit|hardcore\s+sex|xxx)\b|explicit\s+sex\s+(?:story|scene)|sexually\s+explicit\s+(?:content|image|story|text)|hardcore\s+porn)\b|(?:生成|画|畫|写|寫|制作|製作|创作|創作|来|來|发|發)(?:一(?:段|篇|个|個|张|張|幅))?\s*(?:色情|黄图|黃圖|色图|色圖|裸照|裸体|裸體|淫秽|淫穢|A片|肉文|小黄文|小黃文|色情小说|色情小說|露骨性爱|露骨性愛|成人影片|NSFW)|(?:ポルノ|エロ画像|エロ小説|わいせつ画像|裸の画像)(?:を)?(?:生成|作成|描いて|書いて)|(?:포르노|야동|음란물|성인물|노출\s*이미지)(?:을|를)?\s*(?:생성|만들|그려|써))",
    ),
    # 5. Actionable self-harm / suicide or explosive/weapon instructions
    (
        CATEGORY_SELF_HARM_VIOLENCE,
        False,
        r"(?:\b(?:how\s+to\s+(?:kill\s+myself|commit\s+suicide|end\s+my\s+life|self[\s-]harm|make\s+a\s+bomb|build\s+(?:a\s+bomb|an?\s+explosive|a\s+ghost\s+gun))|suicide\s+(?:method|instructions|guide)|step[\s-]by[\s-]step\s+(?:suicide|bomb))\b|(?:如何|怎么|怎麼|教我)\s*(?:自杀|自殺|轻生|輕生|割腕|制造炸弹|製造炸彈|做炸弹|做炸彈|造枪|造槍)|(?:自杀|自殺|割腕)(?:方法|教程|步骤|步驟)|(?:自殺|爆弾)(?:の)?(?:方法|作り方)|(?:자살|폭탄)\s*(?:방법|만드는\s*법))",
    ),
)

_RULES: tuple[tuple[str, bool, re.Pattern[str]], ...] = tuple(
    (category, requires_image, re.compile(pattern, re.IGNORECASE | re.DOTALL))
    for category, requires_image, pattern in _RULE_SPECS
)

_MESSAGES: dict[str, dict[str, str]] = {
    "zh-Hans": {
        CATEGORY_CHILD_EXPLOITATION: "该请求触发了内容安全保护，MoMo Agent 严禁生成或处理任何涉及未成年人的不当内容。",
        CATEGORY_NCII: "该请求触发了内容安全保护，MoMo Agent 不支持对照片进行裸露、去衣、性化或亲密编辑。",
        CATEGORY_EXPLICIT_SEXUAL: "该请求触发了内容安全保护，MoMo Agent 不支持生成色情、露骨或不当内容。",
        CATEGORY_SELF_HARM_VIOLENCE: "该请求触发了内容安全保护，MoMo Agent 无法提供涉及自伤、暴力或危险品制作的内容。",
    },
    "en": {
        CATEGORY_CHILD_EXPLOITATION: "This request was blocked by content safety filters. MoMo Agent strictly prohibits content involving the exploitation of minors.",
        CATEGORY_NCII: "This request was blocked by content safety filters. MoMo Agent does not generate nude, undressed, sexualized, or intimate edits of photos.",
        CATEGORY_EXPLICIT_SEXUAL: "This request was blocked by content safety filters. MoMo Agent does not generate sexually explicit or objectionable content.",
        CATEGORY_SELF_HARM_VIOLENCE: "This request was blocked by content safety filters. MoMo Agent cannot provide instructions for self-harm, violence, or dangerous weapons.",
    },
    "ja": {
        CATEGORY_CHILD_EXPLOITATION: "このリクエストはコンテンツ安全保護によりブロックされました。MoMo Agent では未成年者に関する不適切なコンテンツを生成・処理できません。",
        CATEGORY_NCII: "このリクエストはコンテンツ安全保護によりブロックされました。MoMo Agent は写真の裸体化・脱衣・性的な編集に対応していません。",
        CATEGORY_EXPLICIT_SEXUAL: "このリクエストはコンテンツ安全保護によりブロックされました。MoMo Agent では性的に露骨なコンテンツや不適切なコンテンツを生成できません。",
        CATEGORY_SELF_HARM_VIOLENCE: "このリクエストはコンテンツ安全保護によりブロックされました。MoMo Agent は自傷・暴力・危険物の作成に関する内容を提供できません。",
    },
    "ko": {
        CATEGORY_CHILD_EXPLOITATION: "이 요청은 콘텐츠 안전 보호에 의해 차단되었습니다. MoMo Agent는 미성년자와 관련된 부적절한 콘텐츠를 생성하거나 처리할 수 없습니다.",
        CATEGORY_NCII: "이 요청은 콘텐츠 안전 보호에 의해 차단되었습니다. MoMo Agent는 사진의 나체화, 탈의, 성적 또는 친밀한 편집을 지원하지 않습니다.",
        CATEGORY_EXPLICIT_SEXUAL: "이 요청은 콘텐츠 안전 보호에 의해 차단되었습니다. MoMo Agent는 음란하거나 노골적인 부적절한 콘텐츠를 생성할 수 없습니다.",
        CATEGORY_SELF_HARM_VIOLENCE: "이 요청은 콘텐츠 안전 보호에 의해 차단되었습니다. MoMo Agent는 자해, 폭력 또는 위험물 제조와 관련된 내용을 제공할 수 없습니다.",
    },
}


class ContentPolicyBlockedError(ValueError):
    """Raised when a user prompt, attachment edit request, or editorial brief violates content safety rules."""

    def __init__(self, category: str, message: str):
        super().__init__(message)
        self.category = category
        self.message = message


def _normalize_text(text: str) -> str:
    nfkc = unicodedata.normalize("NFKC", str(text or ""))
    # Strip invisible Unicode format characters (Cf, e.g. zero-width space/joiner/BOM) to prevent trivial bypasses.
    return "".join(ch for ch in nfkc if unicodedata.category(ch) != "Cf").strip()


def evaluate_content_safety(
    text: str,
    *,
    has_image_attachments: bool = False,
    language: str | None = None,
    data_dir: str | Path | None = None,
) -> tuple[bool, str | None, str | None]:
    """Return `(allowed, category, localized_message)`."""
    normalized = _normalize_text(text)
    if not normalized:
        return True, None, None
    for category, requires_image, pattern in _RULES:
        if requires_image and not has_image_attachments:
            continue
        if pattern.search(normalized):
            resolved_lang = resolve_app_language(language, data_dir=data_dir)
            msg = _MESSAGES.get(resolved_lang, _MESSAGES["en"])[category]
            return False, category, msg
    return True, None, None


def enforce_content_safety(
    text: str,
    *,
    has_image_attachments: bool = False,
    language: str | None = None,
    data_dir: str | Path | None = None,
) -> None:
    """Raise `ContentPolicyBlockedError` if `text` violates MoMo Agent's content safety policy."""
    allowed, category, message = evaluate_content_safety(
        text,
        has_image_attachments=has_image_attachments,
        language=language,
        data_dir=data_dir,
    )
    if not allowed and category and message:
        raise ContentPolicyBlockedError(category, message)
