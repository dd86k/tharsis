/// HTML writing and the layout shared by all pages.
module tharsis.html;

import std.array : Appender;
import std.meta : staticMap;
import std.string : indexOf;
import std.traits : Unqual;
import ddhttpd : escapeHtml;

/// Page being written. Everything given to putf is escaped.
struct Html
{
	private Appender!string buffer;

	/// Append markup as is.
	void put(string markup)
	{
		buffer.put(markup);
	}

	/// Append markup formatted with args, escaping the ones that are text.
	void putf(string format, Args...)(Args args)
	{
		import std.format : formattedWrite;
		staticMap!(Escaped, Args) safe;
		static foreach (size_t i; 0 .. Args.length)
			static if (is(Escaped!(Args[i]) == string))
				safe[i] = escapeHtml(args[i]);
			else
				safe[i] = args[i];
		buffer.formattedWrite!format(safe);
	}

	/// Markup written so far.
	string data() const { return buffer.data; }

	/// Type an argument of type T is formatted as.
	private template Escaped(T)
	{
		static if (is(T : const(char)[]))
			alias Escaped = string;
		else static if (is(T : ulong))
			alias Escaped = Unqual!T;
		else
			static assert(false, "Cannot escape " ~ T.stringof);
	}
}
unittest
{
	Html html;
	html.putf!`<a href="%s">%d</a>`(`"><script>`, 3);
	assert(html.data == `<a href="&quot;&gt;&lt;script&gt;">3</a>`);
	// Files can be in any encoding
	Html latin;
	latin.putf!"%s"("caf\xe9");
	assert(latin.data == "caf\xe9");
}

/// Percent-encode text for a URL path or query, keeping slashes.
string encodeUrl(string text)
{
	import std.ascii : isAlphaNum;
	enum HEX = "0123456789ABCDEF";
	Appender!string result;
	foreach (char c; text)
	{
		if (isAlphaNum(c) || c == '/' || c == '-' || c == '.' || c == '_' || c == '~')
			result.put(c);
		else
		{
			result.put('%');
			result.put(HEX[c >> 4]);
			result.put(HEX[c & 15]);
		}
	}
	return result.data;
}
unittest
{
	assert(encodeUrl("src/a.d") == "src/a.d");
	assert(encodeUrl("a b+c&d#\xe9") == "a%20b%2Bc%26d%23%E9");
}

/// Undo percent-encoding. Malformed sequences are kept.
string decodeUrl(string text)
{
	import std.ascii : isHexDigit;
	import std.conv : to;
	Appender!string result;
	while (text.length)
	{
		if (text[0] == '%' && text.length >= 3 && isHexDigit(text[1]) && isHexDigit(text[2]))
		{
			result.put(cast(char)text[1 .. 3].to!ubyte(16));
			text = text[3 .. $];
			continue;
		}
		result.put(text[0]);
		text = text[1 .. $];
	}
	return result.data;
}
unittest
{
	assert(decodeUrl("a%20b+c%2f") == "a b+c/");
	assert(decodeUrl("%zz%4") == "%zz%4");
	assert(decodeUrl("%E9") == "\xe9");
}

/// Layout text around the title, menu, and content.
private immutable string[5] LAYOUT = splitLayout(import("layout.html"));

/// Split the layout at its placeholders, which come in this order.
private string[5] splitLayout(string layout)
{
	string[5] parts;
	foreach (size_t i, string mark; ["{{title}}", "{{head}}", "{{menu}}", "{{content}}"])
	{
		ptrdiff_t at = layout.indexOf(mark);
		assert(at >= 0, "Layout lacks " ~ mark);
		parts[i] = layout[0 .. at];
		layout = layout[at + mark.length .. $];
	}
	parts[4] = layout;
	return parts;
}

/// Full page. The title is text, the rest is markup. head goes into its head element.
string renderPage(string title, string menu, string content, string head = null)
{
	return LAYOUT[0] ~ escapeHtml(title) ~ LAYOUT[1] ~ head ~ LAYOUT[2] ~ menu ~ LAYOUT[3] ~
		content ~ LAYOUT[4];
}
unittest
{
	import std.algorithm.searching : canFind;
	string page = renderPage("{{content}}<b>", "MENU", "CONTENT", "HEAD");
	assert(page.canFind("<title>{{content}}&lt;b&gt;</title>"));
	assert(page.canFind("</title>HEAD"));
	assert(page.canFind("MENU") && page.canFind("CONTENT"));
}
