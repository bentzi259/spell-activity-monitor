#!/usr/bin/env python3
"""Adds one release to the Sparkle appcast (stdlib only; called by scripts/appcast.sh, tested by AppcastTests).

  appcast.py --out appcast.xml [--existing old.xml] --version 0.10.3 --build 6 --signature <edSignature> --length <bytes>
             --changelog CHANGELOG.md [--min-os 26.0] [--repo owner/name] [--prerelease|--stable] [--pubdate "<RFC 822>"]

The item for --version replaces an older item with the same version; every other item is kept. Items are listed newest
build first. The description is the CHANGELOG section of that version as simple HTML (headings, lists, **bold**, `code`,
links; everything else is escaped). A pre-release (a version with -alpha/-beta/-rc, or --prerelease) gets
<sparkle:channel>beta</sparkle:channel>, which only updaters that allow the beta channel will offer.
"""
import argparse, re, sys, xml.etree.ElementTree as ET
from email.utils import formatdate
from html import escape

SPARKLE = "http://www.andymatuschak.org/xml-namespaces/sparkle"
DC = "http://purl.org/dc/elements/1.1/"
ET.register_namespace("sparkle", SPARKLE)
ET.register_namespace("dc", DC)
S = "{" + SPARKLE + "}"
DEFAULT_REPO = "bentzi259/spell-activity-monitor"


def changelog_section(text, version):
    """(body, heading) of '## [version] ...' up to the next '## [' heading; (None, None) if missing."""
    lines = text.splitlines()
    for i, l in enumerate(lines):
        m = re.match(r"^## \[" + re.escape(version) + r"\](.*)$", l)
        if m:
            j = i + 1
            while j < len(lines) and not lines[j].startswith("## ["):
                j += 1
            return "\n".join(lines[i + 1:j]).strip("\n"), l
    return None, None


def inline(s):
    """Escape first, then turn the few inline marks into tags (so a '<' in the text can never become markup)."""
    s = escape(s, quote=True)
    s = re.sub(r"`([^`]+)`", r"<code>\1</code>", s)
    s = re.sub(r"\*\*([^*]+)\*\*", r"<strong>\1</strong>", s)
    s = re.sub(r"\[([^\]]+)\]\((https?://[^\s)]+)\)", r'<a href="\2">\1</a>', s)
    return s


def markdown_to_html(md):
    out, in_list, para = [], False, []

    def flush():
        nonlocal para
        if para:
            out.append("<p>" + inline(" ".join(para)) + "</p>")
            para = []

    for raw in md.splitlines():
        l = raw.rstrip()
        m_h = re.match(r"^(#{3,4})\s+(.*)$", l)
        m_li = re.match(r"^[-*]\s+(.*)$", l)
        if m_li:
            flush()
            if not in_list:
                out.append("<ul>")
                in_list = True
            out.append("<li>" + inline(m_li.group(1)) + "</li>")
            continue
        if in_list and l.startswith("  ") and l.strip():   # a wrapped list line
            out[-1] = out[-1][:-5] + " " + inline(l.strip()) + "</li>"
            continue
        if in_list:
            out.append("</ul>")
            in_list = False
        if m_h:
            flush()
            out.append("<h3>" + inline(m_h.group(2)) + "</h3>")
        elif not l.strip():
            flush()
        else:
            para.append(l.strip())
    flush()
    if in_list:
        out.append("</ul>")
    return "\n".join(out)


def new_feed(repo):
    rss = ET.Element("rss", {"version": "2.0"})
    ch = ET.SubElement(rss, "channel")
    ET.SubElement(ch, "title").text = "Spell"
    ET.SubElement(ch, "link").text = f"https://github.com/{repo}"
    ET.SubElement(ch, "description").text = "Spell updates"
    ET.SubElement(ch, "language").text = "en"
    return rss


def build_item(a, notes_html, prerelease):
    it = ET.Element("item")
    ET.SubElement(it, "title").text = f"Spell {a.version}"
    ET.SubElement(it, "pubDate").text = a.pubdate or formatdate(usegmt=True)
    ET.SubElement(it, S + "version").text = str(a.build)
    ET.SubElement(it, S + "shortVersionString").text = a.version
    ET.SubElement(it, S + "minimumSystemVersion").text = a.min_os
    if prerelease:
        ET.SubElement(it, S + "channel").text = "beta"
    ET.SubElement(it, "description").text = notes_html
    ET.SubElement(it, "enclosure", {
        "url": f"https://github.com/{a.repo}/releases/download/v{a.version}/Spell-{a.version}.zip",
        "length": str(a.length),
        "type": "application/octet-stream",
        S + "edSignature": a.signature,
    })
    return it


def item_build(it):
    v = it.find(S + "version")
    try:
        return int(v.text)
    except (AttributeError, TypeError, ValueError):
        return -1


def main(argv=None):
    p = argparse.ArgumentParser()
    p.add_argument("--out", required=True)
    p.add_argument("--existing")
    p.add_argument("--version", required=True)
    p.add_argument("--build", required=True, type=int)
    p.add_argument("--signature", required=True)
    p.add_argument("--length", required=True, type=int)
    p.add_argument("--changelog", required=True)
    p.add_argument("--min-os", default="26.0")
    p.add_argument("--repo", default=DEFAULT_REPO)
    p.add_argument("--pubdate")
    g = p.add_mutually_exclusive_group()
    g.add_argument("--prerelease", action="store_true", default=None)
    g.add_argument("--stable", dest="prerelease", action="store_false")
    a = p.parse_args(argv)

    body, heading = changelog_section(open(a.changelog, encoding="utf-8").read(), a.version)
    if body is None:
        sys.exit(f"appcast: no '## [{a.version}]' section in {a.changelog}")
    # Only a version like 0.12.0-beta.1, or --prerelease, is on the beta channel. "(beta)" in the heading is just the project's maturity label:
    # those releases are on the default channel, so every user sees them without switching "Include beta versions" on.
    prerelease = a.prerelease if a.prerelease is not None else bool(re.search(r"-(alpha|beta|rc)", a.version, re.I))

    if a.existing:
        tree = ET.parse(a.existing)
        rss = tree.getroot()
    else:
        rss = new_feed(a.repo)
    ch = rss.find("channel")
    kept = [it for it in ch.findall("item") if (it.findtext(S + "shortVersionString") or "") != a.version]
    for it in ch.findall("item"):
        ch.remove(it)
    items = sorted(kept + [build_item(a, markdown_to_html(body), prerelease)], key=item_build, reverse=True)
    for it in items:
        ch.append(it)
    ET.indent(rss, space="  ")
    ET.ElementTree(rss).write(a.out, encoding="utf-8", xml_declaration=True)


if __name__ == "__main__":
    main()
