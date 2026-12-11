#!/usr/bin/env python3
# 从 docs/*.md 生成 site/docs/*.html。零依赖（只用标准库），因为这套站点故意不装
# 任何前端工具链：仓库里能跑的东西越少，别人接手时越不需要相信我。
#
# 为什么不手搓 HTML：文档里的终端输出与表格必须和 docs/*.md 一字节不差，手抄一定会错。
# 生成物也提交进仓库，这样 Pages 的 workflow 不用装 Python、也不依赖构建能不能复现。
#
# 用法：python3 site/build.py
import html
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DOCS_SRC = os.path.join(ROOT, "docs")
DOCS_OUT = os.path.join(ROOT, "site", "docs")
ASSETS = os.path.join(ROOT, "site", "assets")

# 侧栏的文档顺序就是阅读顺序
NAV = [
    ("getting-started.md", "开始用"),
    ("cli.md", "命令"),
    ("backup.md", "备份与恢复"),
    ("ssh-agent.md", "当 SSH agent 用"),
    ("infisical-compat.md", "兼容 infisical"),
    ("security-model.md", "安全模型"),
    ("roadmap.md", "路线图"),
]

REPO = "https://github.com/mizuka-wu/keyland"
GENERATED = {name for name, _ in NAV}

DOC_DESC = {
    "getting-started.md": "装、初始化、跑通",
    "cli.md": "每条命令与退出码",
    "backup.md": ".klb 容器与两种密钥来源",
    "ssh-agent.md": "SSH_AUTH_SOCK 行为细节",
    "infisical-compat.md": "只读 API 面与官方 CLI",
    "security-model.md": "威胁模型与已知弱点",
    "roadmap.md": "已交付与接下来",
}

def esc(s):
    return html.escape(s, quote=False)


def slugify(text, used):
    s = re.sub(r"[^\w\u4e00-\u9fff-]+", "-", text.strip().lower()).strip("-")
    if not s:
        s = "sec"
    base, n = s, 2
    while s in used:
        s = "%s-%d" % (base, n)
        n += 1
    used.add(s)
    return s


def inline(s, srcdir="docs"):
    """行内：先转义，再按 `code` → **粗** → [文字](链接) 的顺序替换。"""
    out = esc(s)
    # code span 先占位，里面的 * [ ] 不该再被当成标记
    spans = []

    def stash(m):
        spans.append("<code>%s</code>" % m.group(1))
        return "\x00%d\x00" % (len(spans) - 1)

    out = re.sub(r"`([^`]+)`", stash, out)
    out = re.sub(r"\*\*([^*]+)\*\*", r"<strong>\1</strong>", out)
    out = re.sub(r"(?<!\*)\*([^*\n]+)\*(?!\*)", r"<em>\1</em>", out)

    def link(m):
        text, href = m.group(1), m.group(2)
        if href.startswith("http") or href.startswith("mailto:"):
            return '<a href="%s" rel="noopener">%s</a>' % (href, text)
        if href.startswith("#"):
            return '<a href="%s">%s</a>' % (href, text)
        # 相对链接：锚点留着，主体单独判定
        target, _, frag = href.partition("#")
        frag = ("#" + frag) if frag else ""
        if target.endswith(".md"):
            name = os.path.basename(target)
            if name in GENERATED:
                return '<a href="%s%s">%s</a>' % (name[:-3] + ".html", frag, text)
            # DESIGN / RESEARCH / 上游转载说明这类只活在仓库里，指向 blob 而不是编一页出来
            repo_path = posixpath.normpath(posixpath.join(srcdir, target))
            return '<a href="%s/blob/main/%s%s" rel="noopener">%s</a>' % (REPO, repo_path, frag, text)
        return '<a href="%s%s">%s</a>' % (target, frag, text)

    out = re.sub(r"\[([^\]]+)\]\(([^)\s]+)\)", link, out)
    out = re.sub(r"\x00(\d+)\x00", lambda m: spans[int(m.group(1))], out)
    return out


def render(md):
    """把 markdown 子集翻成 HTML，返回 (正文, 一级标题, h2 目录)。"""
    lines = md.split("\n")
    out = []
    toc = []
    used = set()
    title = None
    i = 0
    para = []

    def flush_para():
        if para:
            out.append("<p>%s</p>" % inline(" ".join(para)))
            para.clear()

    while i < len(lines):
        ln = lines[i]
        st = ln.strip()

        if st.startswith("```"):
            flush_para()
            lang = st[3:].strip() or "text"
            i += 1
            buf = []
            while i < len(lines) and not lines[i].strip().startswith("```"):
                buf.append(lines[i])
                i += 1
            i += 1  # 收尾的 ```
            out.append(
                '<pre class="term" data-lang="%s"><code>%s</code></pre>'
                % (esc(lang), esc("\n".join(buf)))
            )
            continue

        m = re.match(r"^(#{1,4})\s+(.*)$", st)
        if m:
            flush_para()
            lvl = len(m.group(1))
            txt = m.group(2).strip()
            hid = slugify(re.sub(r"`", "", txt), used)
            if lvl == 1 and title is None:
                title = txt
                out.append('<h1 id="%s">%s</h1>' % (hid, inline(txt)))
            else:
                out.append('<h%d id="%s">%s</h%d>' % (lvl, hid, inline(txt), lvl))
                if lvl == 2:
                    toc.append((hid, re.sub(r"`", "", txt)))
            i += 1
            continue

        if st.startswith("|") and i + 1 < len(lines) and re.match(r"^\|[\s:|-]+\|$", lines[i + 1].strip()):
            flush_para()
            head = [c.strip() for c in st.strip("|").split("|")]
            i += 2
            rows = []
            while i < len(lines) and lines[i].strip().startswith("|"):
                rows.append([c.strip() for c in lines[i].strip().strip("|").split("|")])
                i += 1
            t = ["<div class=\"tblwrap\"><table><thead><tr>"]
            t += ["<th>%s</th>" % inline(c) for c in head]
            t.append("</tr></thead><tbody>")
            for r in rows:
                t.append("<tr>" + "".join("<td>%s</td>" % inline(c) for c in r) + "</tr>")
            t.append("</tbody></table></div>")
            out.append("".join(t))
            continue

        if re.match(r"^-\s+", st):
            flush_para()
            items = []
            while i < len(lines) and re.match(r"^-\s+", lines[i].strip()):
                items.append(re.sub(r"^-\s+", "", lines[i].strip()))
                i += 1
            lis = []
            for it in items:
                chk = re.match(r"^\[( |x|X)\]\s+(.*)$", it)
                if chk:
                    mark = "☑ " if chk.group(1) in "xX" else "☐ "
                    lis.append("<li class=\"task\">%s%s</li>" % (mark, inline(chk.group(2))))
                else:
                    lis.append("<li>%s</li>" % inline(it))
            out.append("<ul>%s</ul>" % "".join(lis))
            continue

        if re.match(r"^\d+\.\s+", st):
            flush_para()
            items = []
            while i < len(lines) and re.match(r"^\d+\.\s+", lines[i].strip()):
                items.append(re.sub(r"^\d+\.\s+", "", lines[i].strip()))
                i += 1
            out.append("<ol>%s</ol>" % "".join("<li>%s</li>" % inline(x) for x in items))
            continue

        if st.startswith("> "):
            flush_para()
            buf = []
            while i < len(lines) and lines[i].strip().startswith("> "):
                buf.append(re.sub(r"^>\s+", "", lines[i].strip()))
                i += 1
            out.append("<blockquote><p>%s</p></blockquote>" % inline(" ".join(buf)))
            continue

        if st in ("---", "***"):
            flush_para()
            out.append("<hr>")
            i += 1
            continue

        if st == "":
            flush_para()
            i += 1
            continue

        para.append(st)
        i += 1

    flush_para()
    return "\n".join(out), title, toc


PAGE = """<!DOCTYPE html>
<!-- 由 site/build.py 从 docs/{src} 生成。改文档，然后跑 `python3 site/build.py`；
     直接改这个文件的话，下次生成就会被覆盖。 -->
<html lang="zh">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>{title} · keyland</title>
<meta name="description" content="{desc}">
<link rel="icon" href="../assets/keyland.svg" type="image/svg+xml">
<link rel="stylesheet" href="../assets/keyland.css">
</head>
<body>
<header class="top">
  <a class="brand" href="../index.html"><span class="mark">{svg}</span>keyland</a>
  <nav class="nav">{nav}</nav>
</header>
<div class="layout">
  <aside class="side">
    <h2>文档</h2>
    <ul class="docnav">{navli}</ul>
    {tocblock}
  </aside>
  <main>
    <article>{body}</article>
    <footer class="pgfoot">
      <p>这一页由 <code>docs/{src}</code> 生成 · 代码与文档同在
        <a href="https://github.com/mizuka-wu/keyland" rel="noopener">mizuka-wu/keyland</a>。</p>
    </footer>
  </main>
</div>
</body>
</html>
"""

TOCBLOCK = """    <h2>本页</h2>
    <ul class="toc">{toc}</ul>"""


def nav_html():
    return " ".join(
        '<a href="%s">%s</a>' % (name[:-3] + ".html", label) for name, label in NAV
    )


def nav_li(current=None):
    # 侧栏必须是真 <li>：直接把顶栏那串 <a> 塞进 <ul>，六条会挤成一行
    out = []
    for name, label in NAV:
        cur = ' aria-current="page"' if name == current else ""
        out.append('<li><a href="%s"%s>%s</a></li>' % (name[:-3] + ".html", cur, label))
    return "".join(out)


def main():
    if not os.path.isdir(DOCS_SRC):
        sys.exit("找不到 docs/ 目录")
    os.makedirs(DOCS_OUT, exist_ok=True)
    os.makedirs(ASSETS, exist_ok=True)

    svg = ""
    svgpath = os.path.join(ASSETS, "keyland.svg")
    if os.path.exists(svgpath):
        with open(svgpath, encoding="utf-8") as f:
            svg = f.read().strip()
        # 内联进来，省一次请求，也让 brand 能跟着 currentColor 走
        svg = re.sub(r"^<\?xml[^>]*\?>", "", svg)
        svg = re.sub(r"<svg ", '<svg class="glyph" aria-hidden="true" ', svg, count=1)

    nav = nav_html()
    made = []
    for src, label in NAV:
        p = os.path.join(DOCS_SRC, src)
        if not os.path.exists(p):
            sys.exit("缺文档：" + src)
        with open(p, encoding="utf-8") as f:
            body, title, toc = render(f.read())
        title = title or label
        toc_html = "".join('<li><a href="#%s">%s</a></li>' % (h, esc(t)) for h, t in toc)
        out = PAGE.format(
            src=src,
            title=esc(title),
            desc=esc("%s —— keyland 文档：%s" % (DOC_DESC.get(src, label), label)),
            svg=svg,
            nav=nav,
            navli=nav_li(src),
            tocblock=(TOCBLOCK.format(toc=toc_html) if toc_html else ""),
            body=body,
        )
        dst = os.path.join(DOCS_OUT, src[:-3] + ".html")
        with open(dst, "w", encoding="utf-8") as f:
            f.write(out)
        made.append(os.path.relpath(dst, ROOT))

    print("生成 %d 页：" % len(made))
    for m in made:
        print("  " + m)
    print("首页与 404 是手写的，不在这里生成。")


if __name__ == "__main__":
    main()
