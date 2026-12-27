"""中文句子切分，服务端与命令行客户端共用。"""

import re

# 句末标点（保留在句子里）；顿号、逗号不在此处，除非单句过长再切
_SENT_END = re.compile(r"[^。！？!?；;\n]+[。！？!?；;]*|[。！？!?；;]+")
# 长句内的次级停顿
_SOFT = re.compile(r"[^，,、：:]+[，,、：:]*|[，,、：:]+")
MAX_CHARS = 60


def split_sentences(text):
    """把文本按标点切句；过长的句子再按逗号或硬切分块。"""
    text = (text or "").strip()
    if not text:
        return []
    out = []
    for line in text.splitlines():
        for m in _SENT_END.finditer(line):
            part = m.group(0).strip()
            if not part:
                continue
            if len(part) > MAX_CHARS:
                out.extend(_split_long(part))
            else:
                out.append(part)
    return out


def _split_long(part):
    pieces = []
    buf = ""
    for m in _SOFT.finditer(part):
        seg = m.group(0)
        if buf and len(buf) + len(seg) > MAX_CHARS:
            pieces.append(buf.strip())
            buf = ""
        buf += seg
        if len(buf) >= MAX_CHARS:
            pieces.append(buf.strip())
            buf = ""
    if buf.strip():
        pieces.append(buf.strip())
    # 没有标点的超长句：按 MAX_CHARS 硬切
    final = []
    for p in pieces:
        while len(p) > MAX_CHARS:
            final.append(p[:MAX_CHARS])
            p = p[MAX_CHARS:]
        if p.strip():
            final.append(p.strip())
    return final
