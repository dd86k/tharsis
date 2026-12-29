/// Markdown rendering for untrusted documents.
///
/// Every tag in the result is written here, from fixed names and escaped
/// attributes. Raw HTML in a document is parsed, and only harmless elements are
/// written back, always closed inside of the element they were opened in.
module tharsis.markdown;

import std.algorithm.searching : canFind, startsWith;
import std.array : Appender, replicate;
import std.ascii : isDigit, toLower;
import std.conv : text, to;
import std.string : indexOf, indexOfAny;
import std.typecons : Nullable, nullable;
import commonmarkd.md4c;
import ddhttpd : escapeHtml;
import tharsis.git : cut, TreePath;
import tharsis.html : decodeUrl, encodeUrl, Html;

/// URL of a repository page ("files" or "raw") about path.
alias FileUrl = string delegate(string page, TreePath path);

/// Issue or pull request that text refers to.
struct Reference
{
	string url;
	/// Text to show on hover.
	string title;
}

/// Look up a reference by its sign, '#' or '!', and number. Null if there is no such one.
alias FindReference = Nullable!Reference delegate(char sign, long number);

/// Render a document at the root of a repository to markup. Has links for references
/// unless findReference is null.
string renderMarkdown(string document, FileUrl fileUrl, FindReference findReference = null)
{
	import std.encoding : sanitize;

	// NOTE: The parser reads past the end of its input, see md_is_inline_link_spec
	enum PADDING = "\n" ~ "\0".replicate(64);
	enum BOM = "\uFEFF";
	document = sanitize(document);
	if (document.startsWith(BOM))
		document = document[BOM.length .. $];
	string padded = document ~ PADDING;

	Renderer renderer = new Renderer(fileUrl, findReference);
	MD_PARSER parser;
	parser.flags = MD_DIALECT_GITHUB;
	parser.enter_block = cast(typeof(parser.enter_block))&forward!("enterBlock", int, void*);
	parser.leave_block = cast(typeof(parser.leave_block))&forward!("leaveBlock", int, void*);
	parser.enter_span = cast(typeof(parser.enter_span))&forward!("enterSpan", int, void*);
	parser.leave_span = cast(typeof(parser.leave_span))&forward!("leaveSpan", int, void*);
	parser.text = cast(typeof(parser.text))&forward!("putText", int, const(char)*, uint);
	int status = md_parse(padded.ptr, (document.length + 1).to!uint, &parser, cast(void*)renderer);
	if (renderer.failure)
		throw renderer.failure;
	if (status)
		throw new Exception("Cannot parse Markdown");
	return renderer.html.data;
}

private:

/// Before section IDs, to keep them apart from those of the page.
enum SECTION_PREFIX = "readme-";

/// Elements that can be open at once before raw HTML ones are ignored.
enum DEPTH_MAX = 100;

/// Different references looked up in a document, those after stay text.
enum REFERENCES_MAX = 100;

/// Elements raw HTML can open, besides links and images.
static immutable string[] RAW_ELEMENTS = [
	"b", "blockquote", "center", "code", "dd", "del", "details", "div", "dl", "dt",
	"em", "h1", "h2", "h3", "h4", "h5", "h6", "i", "ins", "kbd", "li", "ol", "p",
	"pre", "s", "samp", "strong", "sub", "summary", "sup", "table", "tbody", "td",
	"th", "thead", "tr", "ul", "var",
];

/// Destination of a link or image.
struct Link
{
	enum Kind { rejected, external, section, file }
	Kind kind;
	/// Address of an external link.
	string url;
	/// Name of a section, or part of a file like "L10".
	string fragment;
	/// File in the repository.
	TreePath path;

	/// Destination from a decoded URL. Anything unusual is rejected.
	static Link parse(string text)
	{
		import std.string : strip;

		// Browsers ignore these, so they could hide a scheme
		Appender!string clean;
		foreach (char c; text)
			if (c >= ' ' && c != 0x7f)
				clean.put(c);
		text = clean.data.strip;
		if (text.length == 0)
			return Link();

		ptrdiff_t mark = text.indexOfAny(":/?#");
		if (mark >= 0 && text[mark] == ':')
		{
			switch (lower(text[0 .. mark]))
			{
			case "http", "https", "mailto":
				return Link(Kind.external, text);
			default:
				return Link();
			}
		}
		if (text.startsWith("//"))
			return Link(Kind.external, text);

		string path = cut(text, '#');
		string fragment = decodeUrl(text);
		if (path.length == 0)
			return Link(Kind.section, null, fragment);

		TreePath target;
		string rest = decodeUrl(cut(path, '?'));
		while (rest.length)
		{
			string segment = cut(rest, '/');
			if (segment == "..")
			{
				if (target.isRoot)
					return Link();
				target = target.parent;
			}
			else if (segment.length && segment != ".")
				target = target.child(segment);
		}
		Nullable!TreePath checked = TreePath.parse(target.toString());
		return checked.isNull ? Link() : Link(Kind.file, null, fragment, checked.get);
	}
}
unittest
{
	assert(Link.parse("HTTPS://x/").kind == Link.Kind.external);
	assert(Link.parse("//x/y").kind == Link.Kind.external);
	assert(Link.parse("mailto:a@b").kind == Link.Kind.external);
	foreach (string bad; ["javascript:x", "JavaScript:x", " java\tscript:x", "\x01javascript:x",
		"data:text/html,x", "vbscript:x", ":", "", "../x", "a/../../x", "a%00b", "%2e%2e/x"])
		assert(Link.parse(bad).kind == Link.Kind.rejected, bad);

	Link link = Link.parse("./docs/../src/a%20b.d?raw=1#L10");
	assert(link.kind == Link.Kind.file);
	assert(link.path.toString() == "src/a b.d");
	assert(link.fragment == "L10");
	assert(Link.parse("/docs/").path.toString() == "docs");
	assert(Link.parse(".").path.isRoot);
	assert(Link.parse("a/b:c").path.toString() == "a/b:c");
	assert(Link.parse(`/\evil.com`).path.toString() == `\evil.com`);
	assert(Link.parse("#Usage").kind == Link.Kind.section);
}

/// Parser callback running a Renderer method. The parser cannot be unwound, so
/// an exception is kept and ends the parsing.
int forward(string method, Args...)(Args args, void* renderer) nothrow
{
	Renderer self = cast(Renderer)renderer;
	try
	{
		__traits(getMember, self, method)(args);
		return 0;
	}
	catch (Exception ex)
	{
		self.failure = ex;
		return 1;
	}
}

/// Writes markup for what the parser finds.
final class Renderer
{
	Html html;
	/// Thrown while rendering, if any.
	Exception failure;

	this(FileUrl fileUrl, FindReference findReference)
	{
		this.fileUrl = fileUrl;
		this.findReference = findReference;
	}

	/// Open a block.
	void enterBlock(int type, void* detail)
	{
		putRaw();
		switch (type)
		{
		case MD_BLOCK_HR:
			html.put("<hr>");
			break;
		case MD_BLOCK_H:
			// The ID comes before the text it is made from
			beforeHeading = html;
			html = Html.init;
			headingText = Appender!string.init;
			open(headingName(detail));
			break;
		case MD_BLOCK_OL:
			uint start = (cast(MD_BLOCK_OL_DETAIL*)detail).start;
			open("ol", start == 1 ? null : attribute("start", start.to!string));
			break;
		case MD_BLOCK_LI:
			MD_BLOCK_LI_DETAIL* item = cast(MD_BLOCK_LI_DETAIL*)detail;
			open("li", item.is_task ? ` class="task"` : null);
			if (item.is_task)
				html.put(item.task_mark == ' ' ? `<input type="checkbox" disabled> ` :
					`<input type="checkbox" disabled checked> `);
			break;
		case MD_BLOCK_CODE:
			open("pre");
			open("code");
			break;
		case MD_BLOCK_TH, MD_BLOCK_TD:
			static immutable string[] ALIGN = [
				MD_ALIGN_DEFAULT: null,
				MD_ALIGN_LEFT:    ` align="left"`,
				MD_ALIGN_CENTER:  ` align="center"`,
				MD_ALIGN_RIGHT:   ` align="right"`,
			];
			open(blockName(type), ALIGN[(cast(MD_BLOCK_TD_DETAIL*)detail).align_]);
			break;
		default:
			if (string name = blockName(type))
				open(name);
		}
	}

	/// Close a block, along with any raw HTML left open in it.
	void leaveBlock(int type, void* detail)
	{
		putRaw();
		images = 0;
		switch (type)
		{
		case MD_BLOCK_DOC:
			while (elements.length)
				closeLast();
			break;
		case MD_BLOCK_H:
			string name = headingName(detail);
			close(name);
			string heading = html.data;
			html = beforeHeading;
			html.putf!`<%s id="%s">`(name, sectionId(headingText.data));
			// Without its opening tag, replaced by the above
			html.put(heading[name.length + 2 .. $]);
			break;
		case MD_BLOCK_CODE:
			close("pre");
			break;
		default:
			if (string name = blockName(type))
				close(name);
		}
	}

	/// Open a span.
	void enterSpan(int type, void* detail)
	{
		putRaw();
		if (type == MD_SPAN_IMG && images++ == 0)
			alt = Appender!string.init;
		if (images)
			return;
		if (type == MD_SPAN_A)
		{
			MD_SPAN_A_DETAIL* link = cast(MD_SPAN_A_DETAIL*)detail;
			openLink(decode(link.href), decode(link.title), Origin.span);
		}
		else
			open(spanName(type), null, Origin.span);
	}

	/// Close a span.
	void leaveSpan(int type, void* detail)
	{
		// NOTE: The parser can close spans that it never opened, like for "[](*)*"
		putRaw();
		if (type == MD_SPAN_IMG)
		{
			if (images == 0 || --images)
				return;
			MD_SPAN_IMG_DETAIL* image = cast(MD_SPAN_IMG_DETAIL*)detail;
			putImage(decode(image.src), alt.data, attribute("title", decode(image.title)));
		}
		else if (images == 0)
			close(type == MD_SPAN_A ? "a" : spanName(type), Origin.span);
	}

	/// Write text.
	void putText(int type, const(char)* pointer, uint length)
	{
		string content = pointer[0 .. length].idup;
		if (type == MD_TEXT_HTML)
		{
			// Can come in pieces, parsed once something else follows
			if (images == 0)
				raw.put(content);
			return;
		}
		putRaw();
		switch (type)
		{
		case MD_TEXT_NULLCHAR: content = "\uFFFD"; break;
		case MD_TEXT_ENTITY:   content = decodeEntity(content); break;
		case MD_TEXT_SOFTBR:   content = "\n"; break;
		case MD_TEXT_BR:
			if (images == 0)
				html.put("<br>");
			content = "\n";
			break;
		default:
		}
		headingText.put(content);
		if (images)
			alt.put(content);
		else if (type == MD_TEXT_NORMAL)
			putWords(content);
		else
			html.put(escapeHtml(content));
	}

private:
	/// What opened an element.
	enum Origin { block, span, raw }

	/// Element waiting for its closing tag.
	static struct Element
	{
		string name;
		Origin origin;
	}

	FileUrl fileUrl;
	FindReference findReference;
	/// Opening tags of links by reference, or null for text
	string[string] references;
	Element[] elements;
	/// Links in elements
	size_t links;
	/// Images being entered, as their text can have more of them
	size_t images;
	/// Text of the outermost image
	Appender!string alt;
	/// Raw HTML not parsed yet
	Appender!string raw;
	/// Markup before the current heading
	Html beforeHeading;
	Appender!string headingText;
	/// Uses of each section ID
	size_t[string] sections;

	/// Write an opening tag. The attributes are markup.
	void open(string name, string attributes = null, Origin origin = Origin.block)
	{
		html.put(text("<", name, attributes, ">"));
		elements ~= Element(name, origin);
		if (name == "a")
			links++;
	}

	/// Close the innermost element.
	void closeLast()
	{
		string name = elements[$ - 1].name;
		elements.length--;
		elements.assumeSafeAppend();
		html.put(text("</", name, ">"));
		if (name == "a")
			links--;
	}

	/// Close the innermost element of that name and origin, and all inside of it.
	/// Spans and raw HTML only close within their block, and raw HTML within its span.
	void close(string name, Origin origin = Origin.block)
	{
		foreach_reverse (size_t i, Element element; elements)
		{
			if (element.origin == origin && element.name == name)
			{
				while (elements.length > i)
					closeLast();
				return;
			}
			if (element.origin < origin)
				return;
		}
	}

	/// URL for a link on this site or elsewhere, or null if it was rejected.
	string address(Link link, string page)
	{
		final switch (link.kind)
		{
		case Link.Kind.rejected: return null;
		case Link.Kind.external: return link.url;
		case Link.Kind.section:  return "#" ~ SECTION_PREFIX ~ encodeUrl(slug(link.fragment));
		case Link.Kind.file:
			string url = fileUrl(page, link.path);
			return link.fragment.length ? url ~ "#" ~ encodeUrl(link.fragment) : url;
		}
	}

	/// Open a link, which leads nowhere if its URL is rejected.
	void openLink(string url, string title, Origin origin)
	{
		Link link = Link.parse(url);
		open("a", attribute("href", address(link, "files")) ~ attribute("title", title) ~
			(link.kind == Link.Kind.external ? ` rel="nofollow"` : null), origin);
	}

	/// Write an image from the repository, or a link to one from elsewhere.
	/// Showing those would tell their host about every visitor.
	void putImage(string url, string alt, string attributes)
	{
		Link link = Link.parse(url);
		if (link.kind == Link.Kind.file)
		{
			html.put(text("<img", attribute("src", address(link, "raw")),
				` alt="`, escapeHtml(alt), `"`, attributes, ">"));
			return;
		}
		if (alt.length == 0)
			alt = "image";
		if (link.kind == Link.Kind.external && links == 0)
			html.putf!`<a href="%s" rel="nofollow">%s</a>`(link.url, alt);
		else
			html.put(escapeHtml(alt));
	}

	/// Write text, with links for its references.
	void putWords(string words)
	{
		size_t done;
		if (findReference && links == 0 && inCode() == false)
			for (size_t at; at < words.length; at++)
			{
				string name = referenceAt(words, at);
				if (name is null)
					continue;
				if (string tag = referenceTag(name))
				{
					html.put(text(escapeHtml(words[done .. at]), tag, name, "</a>"));
					done = at + name.length;
				}
				at += name.length - 1;
			}
		html.put(escapeHtml(words[done .. $]));
	}

	/// Opening tag of the link for a reference like "#12", or null if it is to stay text.
	string referenceTag(string name)
	{
		if (string *known = name in references)
			return *known;
		if (references.length >= REFERENCES_MAX)
			return null;
		Nullable!Reference found = findReference(name[0], name[1 .. $].to!long);
		string tag = found.isNull ? null :
			text("<a", attribute("href", found.get.url), attribute("title", found.get.title), ">");
		references[name] = tag;
		return tag;
	}

	/// True if raw HTML put the text in code.
	bool inCode()
	{
		foreach (ref Element element; elements)
			switch (element.name)
			{
			case "code", "kbd", "pre", "samp": return true;
			default:
			}
		return false;
	}

	/// ID for a heading, numbered when it was used before.
	string sectionId(string heading)
	{
		string id = slug(heading);
		size_t uses = sections.get(id, 0);
		sections[id] = uses + 1;
		return SECTION_PREFIX ~ (uses ? text(id, "-", uses) : id);
	}

	/// Write the raw HTML gathered so far, keeping harmless elements only.
	void putRaw()
	{
		if (raw.data.length == 0)
			return;
		string rest = raw.data;
		raw = Appender!string.init;
		string lowered = lower(rest);

		/// Skip past the next mark, or everything if there is none.
		void skip(string mark)
		{
			ptrdiff_t at = lowered[$ - rest.length .. $].indexOf(mark);
			rest = at < 0 ? null : rest[at + mark.length .. $];
		}

		while (rest.length)
		{
			ptrdiff_t start = rest.indexOf('<');
			string words = start < 0 ? rest : rest[0 .. start];
			putWords(decodeEntities(words));
			rest = rest[words.length .. $];
			if (rest.startsWith("<!--"))
				skip("-->");
			else if (rest.startsWith("<!") || rest.startsWith("<?"))
				skip(">");
			else if (rest.length)
			{
				RawTag tag = RawTag.parse(rest);
				if (tag.name.length == 0)
				{
					html.put("&lt;");
					rest = rest[1 .. $];
				}
				else if (tag.closing)
					close(tag.name, Origin.raw);
				else if (tag.name == "script" || tag.name == "style")
					skip("</" ~ tag.name);
				else
					putRawTag(tag);
			}
		}
	}

	/// Write an opening tag from raw HTML if it is allowed.
	void putRawTag(ref RawTag tag)
	{
		string get(string name)
		{
			return tag.attributes.get(name, null);
		}
		string number(string name)
		{
			string value = get(name);
			foreach (char c; value)
				if (isDigit(c) == false)
					return null;
			return value.length <= 4 ? attribute(name, value) : null;
		}

		switch (tag.name)
		{
		case "br", "hr":
			html.put(text("<", tag.name, ">"));
			return;
		case "img":
			putImage(get("src"), get("alt"),
				attribute("title", get("title")) ~ number("width") ~ number("height"));
			return;
		default:
		}
		if (elements.length >= DEPTH_MAX)
			return;
		if (tag.name == "a")
		{
			if (links == 0)
				openLink(get("href"), get("title"), Origin.raw);
			return;
		}

		foreach (string name; RAW_ELEMENTS)
		{
			if (name != tag.name)
				continue;
			string attributes = number("start") ~ number("colspan") ~ number("rowspan");
			string side = lower(get("align"));
			if (side == "left" || side == "center" || side == "right")
				attributes ~= attribute("align", side);
			if (name == "details" && "open" in tag.attributes)
				attributes ~= " open";
			open(name, attributes, Origin.raw);
			return;
		}
	}
}

/// Opening or closing tag in raw HTML.
struct RawTag
{
	/// Lowercase name, or null if it was not a tag.
	string name;
	bool closing;
	/// Decoded values by lowercase name.
	string[string] attributes;

	/// Remove the tag that text starts with. Left as is if there is none.
	static RawTag parse(ref string text)
	{
		import std.ascii : isAlpha, isWhite;

		string rest = text[1 .. $];
		RawTag tag;
		if (rest.startsWith("/"))
		{
			tag.closing = true;
			rest = rest[1 .. $];
		}
		if (rest.length == 0 || isAlpha(rest[0]) == false)
			return RawTag();

		/// Take characters up to one of stops or a space.
		string take(string stops)
		{
			size_t end;
			while (end < rest.length && isWhite(rest[end]) == false && stops.indexOf(rest[end]) < 0)
				end++;
			string taken = rest[0 .. end];
			rest = rest[end .. $];
			return taken;
		}
		void skipSpaces()
		{
			while (rest.length && isWhite(rest[0]))
				rest = rest[1 .. $];
		}

		tag.name = lower(take("/>"));
		while (true)
		{
			skipSpaces();
			if (rest.length == 0)
				break;
			if (rest[0] == '>')
			{
				rest = rest[1 .. $];
				break;
			}
			if (rest[0] == '/')
			{
				rest = rest[1 .. $];
				continue;
			}
			// A name can start with an equal sign
			string first = rest[0 .. 1];
			rest = rest[1 .. $];
			string key = lower(first ~ take("/>="));
			skipSpaces();
			string value;
			if (rest.startsWith("="))
			{
				rest = rest[1 .. $];
				skipSpaces();
				if (rest.length && (rest[0] == '"' || rest[0] == '\''))
				{
					char quote = rest[0];
					rest = rest[1 .. $];
					value = cut(rest, quote);
				}
				else
					value = take(">");
			}
			if (key !in tag.attributes)
				tag.attributes[key] = decodeEntities(value);
		}
		text = rest;
		return tag;
	}
}
unittest
{
	string html = `<IMG src="a>b" ALT='x &amp; y' width=10 src=no hidden/>rest`;
	RawTag tag = RawTag.parse(html);
	assert(tag.name == "img" && tag.closing == false);
	assert(tag.attributes["src"] == "a>b");
	assert(tag.attributes["alt"] == "x & y");
	assert(tag.attributes["width"] == "10");
	assert("hidden" in tag.attributes);
	assert(html == "rest");
	html = "</p >x";
	assert(RawTag.parse(html).closing && html == "x");
	html = "< b";
	assert(RawTag.parse(html).name is null && html == "< b");
	foreach (string cutShort; ["<a", "<a ", "<a b", "<a b=", `<a b="`, `<a b="c`, "<a/"])
	{
		html = cutShort;
		assert(RawTag.parse(html).name == "a" && html.length == 0, cutShort);
	}
}

/// Markup for an attribute, or null if it has no value.
string attribute(string name, string value)
{
	return value.length ? text(" ", name, `="`, escapeHtml(value), `"`) : null;
}

/// Reference like "#12" or "!12" at an index of text, or null if there is none.
string referenceAt(string text, size_t at)
{
	import std.range.primitives : back, front;
	import std.uni : isAlphaNum;

	/// Most digits, which always fit in a long
	enum DIGITS_MAX = 18;
	if (text[at] != '#' && text[at] != '!')
		return null;
	size_t end = at + 1;
	while (end < text.length && isDigit(text[end]))
		end++;
	size_t digits = end - at - 1;
	if (digits == 0 || digits > DIGITS_MAX || text[at + 1] == '0')
		return null;
	if (at)
	{
		dchar before = text[0 .. at].back;
		if (isAlphaNum(before) || "_#!&/".canFind(before))
			return null;
	}
	if (end < text.length)
	{
		dchar after = text[end .. $].front;
		if (isAlphaNum(after) || after == '_')
			return null;
	}
	return text[at .. end];
}
unittest
{
	assert(referenceAt("#12", 0) == "#12" && referenceAt("(!3)", 1) == "!3" && referenceAt("É #1.", 3) == "#1");
	foreach (string bad; ["a#1", "é#1", "_#1", "##1", "!#1", "&#1", "/#1", " #", " #x", " #0", " #01", " #1a",
		" #1é", " #1_", " #1234567890123456789"])
		assert(referenceAt(bad, bad.indexOf('#', 1)) is null, bad);
}

/// Name of the element for a block, or null if it has none.
string blockName(int type)
{
	switch (type)
	{
	case MD_BLOCK_QUOTE: return "blockquote";
	case MD_BLOCK_UL:    return "ul";
	case MD_BLOCK_OL:    return "ol";
	case MD_BLOCK_LI:    return "li";
	case MD_BLOCK_P:     return "p";
	case MD_BLOCK_TABLE: return "table";
	case MD_BLOCK_THEAD: return "thead";
	case MD_BLOCK_TBODY: return "tbody";
	case MD_BLOCK_TR:    return "tr";
	case MD_BLOCK_TH:    return "th";
	case MD_BLOCK_TD:    return "td";
	default:             return null;
	}
}

/// Name of the element for a heading.
string headingName(void* detail)
{
	return text("h", (cast(MD_BLOCK_H_DETAIL*)detail).level);
}

/// Name of the element for a span other than links and images.
string spanName(int type)
{
	switch (type)
	{
	case MD_SPAN_EM:     return "em";
	case MD_SPAN_STRONG: return "strong";
	case MD_SPAN_DEL:    return "del";
	default:             return "code";
	}
}

/// Text with ASCII letters in lowercase.
string lower(string text)
{
	char[] result = text.dup;
	foreach (ref char c; result)
		c = toLower(c);
	return cast(string)result;
}

/// Name for a section, made like GitHub does so that existing links work.
string slug(string heading)
{
	import std.string : strip;
	import std.uni : isAlphaNum, isMark, toLower;
	Appender!string result;
	foreach (dchar c; heading.strip)
	{
		if (c == ' ' || c == '\n')
			result.put('-');
		else if (c == '-' || c == '_' || isAlphaNum(c) || isMark(c))
			result.put(toLower(c));
	}
	return result.data;
}
unittest
{
	assert(slug("Build & run (Linux)") == "build--run-linux");
	assert(slug(" Été_2-x ") == "été_2-x");
}

/// Text of a parser attribute.
string decode(ref const MD_ATTRIBUTE source)
{
	Appender!string result;
	for (size_t i; source.size && source.substr_offsets[i] < source.size; i++)
	{
		string part = source.text[source.substr_offsets[i] .. source.substr_offsets[i + 1]].idup;
		switch (source.substr_types[i])
		{
		case MD_TEXT_ENTITY:   result.put(decodeEntity(part)); break;
		case MD_TEXT_NULLCHAR: result.put("\uFFFD"); break;
		default:               result.put(part);
		}
	}
	return result.data;
}

/// Text with its character references replaced.
string decodeEntities(string source)
{
	/// Longest reference looked for
	enum LENGTH_MAX = 48;
	Appender!string result;
	while (true)
	{
		ptrdiff_t start = source.indexOf('&');
		if (start < 0)
			break;
		result.put(source[0 .. start]);
		source = source[start .. $];
		ptrdiff_t end = source[0 .. $ < LENGTH_MAX ? $ : LENGTH_MAX].indexOf(';');
		size_t length = end < 0 ? 1 : end + 1;
		result.put(decodeEntity(source[0 .. length]));
		source = source[length .. $];
	}
	result.put(source);
	return result.data;
}

/// Characters for a reference like "&amp;" or "&#38;", or the same text if unknown.
string decodeEntity(string source)
{
	import std.conv : ConvException, ConvOverflowException;
	import std.utf : isValidDchar;

	if (source.length < 4)
		return source;
	if (source[1] == '#')
	{
		bool hex = source[2] == 'x' || source[2] == 'X';
		uint code;
		try
			code = hex ? source[3 .. $ - 1].to!uint(16) : source[2 .. $ - 1].to!uint;
		catch (ConvOverflowException) {} // Replaced like 0
		catch (ConvException)
			return source;
		return code && isValidDchar(code) ? text(cast(dchar)code) : "\uFFFD";
	}
	const(entity)* known = entity_lookup(source.ptr, source.length);
	if (known is null)
		return source;
	string result = text(cast(dchar)known.codepoints[0]);
	return known.codepoints[1] ? result ~ text(cast(dchar)known.codepoints[1]) : result;
}
unittest
{
	assert(decodeEntities("a &amp; b &lt;&#65;&#x42;&hellip;") == "a & b <AB…");
	assert(decodeEntities("&nope; & &; &#; &#x; &#xg; &") == "&nope; & &; &#; &#x; &#xg; &");
	assert(decodeEntities("&#0;&#xD800;&#99999999999;") == "\uFFFD\uFFFD\uFFFD");
}

version (unittest)
{
	/// Render with short URLs.
	string render(string document)
	{
		return renderMarkdown(document, (string page, TreePath path) =>
			text("/", page, "/", encodeUrl(path.toString())));
	}
}
unittest
{
	assert(render("") == "");
	assert(render("# A *b*\n\ntext") == `<h1 id="readme-a-b">A <em>b</em></h1><p>text</p>`);
	assert(render("# A\n# A") == `<h1 id="readme-a">A</h1><h1 id="readme-a-1">A</h1>`);
	assert(render("[x](#A)") == `<p><a href="#readme-a">x</a></p>`);
	assert(render("[x](src/a.d#L2)") == `<p><a href="/files/src/a.d#L2">x</a></p>`);
	assert(render("[x](http://y 'z')") == `<p><a href="http://y" title="z" rel="nofollow">x</a></p>`);
	assert(render("![*x* y](a.png)") == `<p><img src="/raw/a.png" alt="x y"></p>`);
	assert(render("![x](http://y/z.png)") == `<p><a href="http://y/z.png" rel="nofollow">x</a></p>`);
	assert(render("[![x](//y/z.png)](b)") == `<p><a href="/files/b">x</a></p>`);
	assert(render("- [x] a\n- [ ] b") == `<ul><li class="task"><input type="checkbox" disabled checked> a</li>`~
		`<li class="task"><input type="checkbox" disabled> b</li></ul>`);
	assert(render("|a|b|\n|---|--:|\n|1|2|") == `<table><thead><tr><th>a</th><th align="right">b</th></tr></thead>`~
		`<tbody><tr><td>1</td><td align="right">2</td></tr></tbody></table>`);
	assert(render("```d\n<b>\n```") == "<pre><code>&lt;b&gt;\n</code></pre>");
	assert(render("\uFEFF# A") == `<h1 id="readme-a">A</h1>`);
	assert(render("[x](*)*") == `<p><a href="/files/%2A">x</a></p>`);
	assert(render("a \xff") == "<p>a \uFFFD</p>");
}
unittest
{
	// Raw HTML
	assert(render("a <kbd>b</kbd><br/>") == "<p>a <kbd>b</kbd><br></p>");
	assert(render("a <b onclick=x>b") == "<p>a <b>b</b></p>");
	assert(render("<script>alert(1)</script>").canFind("alert") == false);
	assert(render("<!-- <b>\n\n -->").canFind('b') == false);
	assert(render("<p align=center>\n<img src=a.svg width=9 style=x>\n</p>") ==
		"<p align=\"center\">\n<img src=\"/raw/a.svg\" alt=\"\" width=\"9\">\n</p>\n");
	assert(render("<details open><summary>A</summary>\n\nb\n\n</details>") ==
		"<details open><summary>A</summary>\n<p>b</p></details>\n");
	// Never closes what it did not open
	assert(render("</div></main>x\n\ny </p>") == "x\n<p>y </p>");
	assert(render("> <div>\n\n</div>") == "<blockquote><div>\n</div></blockquote>\n");
	foreach (string bad; ["[x](javascript:alert)", "[x](&#106;avascript:alert)", "<javascript:alert>",
		"<a href='&#x6A;ava&#10;script:alert'>x</a>", "![x](javascript:alert)", "[x]: javascript:alert\n\n[x]"])
		assert(render(bad).canFind("href=") == false && render(bad).canFind("src=") == false, bad);
	assert(render("[x](\"onclick=alert)").canFind(`"onclick`) == false);
}
unittest
{
	// References
	size_t lookups;
	string refer(string document)
	{
		return renderMarkdown(document, (string page, TreePath path) => path.toString(), (char sign, long number)
		{
			lookups++;
			if (number != 1 && number <= 1000)
				return Nullable!Reference();
			return nullable(Reference(text(sign == '#' ? "/i/" : "/p/", number), `"T"`));
		});
	}
	enum ISSUE = `<a href="/i/1" title="&quot;T&quot;">#1</a>`;
	enum PULL = `<a href="/p/1" title="&quot;T&quot;">!1</a>`;
	assert(refer("#1, <&(!1) #2") == "<p>" ~ ISSUE ~ ", &lt;&amp;(" ~ PULL ~ ") #2</p>");
	assert(refer("# A #1") == `<h1 id="readme-a-1">A ` ~ ISSUE ~ "</h1>");
	assert(refer("*#1*") == "<p><em>" ~ ISSUE ~ "</em></p>");
	assert(refer("<p>#1 <b>!1</b></p>") == "<p>" ~ ISSUE ~ " <b>" ~ PULL ~ "</b></p>\n");
	foreach (string plain; [`\#1`, `\!1`, "`#1`", "    #1", "```\n#1\n```", "<code>#1</code>", "a <kbd>*#1*</kbd>",
		"[#1](x)", "<a href=x>#1</a>", "http://x/#1", "![#1](x)", "&#1"])
		assert(refer(plain).canFind("/i/", "/p/") == 0, plain);
	assert(refer("[#1](x) #1") == `<p><a href="x">#1</a> ` ~ ISSUE ~ "</p>");
	assert(render("#1") == "<p>#1</p>");

	// Each is looked up once, and only so many
	lookups = 0;
	refer("#1 #1 #2 #2");
	assert(lookups == 2);
	string many;
	foreach (size_t i; 0 .. REFERENCES_MAX + 10)
		many ~= text("#", 1001 + i, " ");
	lookups = 0;
	string result = refer(many ~ "#1001");
	assert(lookups == REFERENCES_MAX && result.canFind(text(">#", 1000 + REFERENCES_MAX, "</a> #")));
	assert(result.canFind(`">#1001</a></p>`));
}
