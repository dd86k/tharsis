/// Links for what text refers to, like "#12" and "!12".
module tharsis.linker;

import std.algorithm.searching : canFind;
import std.array : Appender;
import std.ascii : isDigit;
import std.conv : text, to;
import std.datetime.systime : SysTime;
import std.string : indexOf;
import std.typecons : Nullable, nullable;
import ddhttpd : escapeHtml;

/// Issue or pull request that text refers to.
struct Reference
{
	string url;
	/// Text to show on hover.
	string title;
	SysTime created;
}

/// Look up a reference by its sign, '#' or '!', and number. Null if there is no such one.
alias FindReference = Nullable!Reference delegate(char sign, long number);

/// Different references that a linker looks up, those after stay text.
enum REFERENCES_MAX = 100;

/// Writes text with links for its references, looking up each once.
final class Linker
{
	/// Links to what find gives, or to nothing if it is null.
	this(FindReference find)
	{
		this.find = find;
	}

	/// Markup of words written at a time, with what is not a reference between open and close.
	/// NOTE: What was created later is not linked. History from a fork or another host has
	///       numbers of that place, which would lead to something unrelated here.
	string link(string words, SysTime written = SysTime.max, string open = null, string close = null)
	{
		Appender!string html;
		void putPlain(string plain)
		{
			if (plain.length == 0)
				return;
			html.put(open);
			html.put(escapeHtml(plain));
			html.put(close);
		}

		size_t done;
		if (find)
			for (size_t at; at < words.length; at++)
			{
				string name = referenceAt(words, at);
				if (name is null)
					continue;
				Nullable!Reference found = look(name);
				if (found.isNull == false && found.get.created <= written)
				{
					putPlain(words[done .. at]);
					html.put(text(`<a href="`, escapeHtml(found.get.url), `" title="`,
						escapeHtml(found.get.title), `">`, name, "</a>"));
					done = at + name.length;
				}
				at += name.length - 1;
			}
		putPlain(words[done .. $]);
		return html.data;
	}

private:
	FindReference find;
	/// Those looked up so far.
	Nullable!Reference[string] known;

	/// What a reference like "#12" is about, or null if it is to stay text.
	Nullable!Reference look(string name)
	{
		if (Nullable!Reference *found = name in known)
			return *found;
		if (known.length >= REFERENCES_MAX)
			return Nullable!Reference();
		Nullable!Reference found = find(name[0], name[1 .. $].to!long);
		known[name] = found;
		return found;
	}
}
unittest
{
	size_t lookups;
	Linker linker = new Linker((char sign, long number)
	{
		lookups++;
		if (number > 2)
			return Nullable!Reference();
		return nullable(Reference(text(sign == '#' ? "/i/" : "/p/", number), `"T"`, SysTime.fromUnixTime(100)));
	});
	enum ISSUE = `<a href="/i/1" title="&quot;T&quot;">#1</a>`;
	enum PULL = `<a href="/p/1" title="&quot;T&quot;">!1</a>`;
	assert(linker.link("<#1> !1, #3") == "&lt;" ~ ISSUE ~ "&gt; " ~ PULL ~ ", #3");
	assert(linker.link("a #1, b", SysTime.max, "<b>", "</b>") == "<b>a </b>" ~ ISSUE ~ "<b>, b</b>");
	assert(linker.link("#3 a", SysTime.max, "<b>", "</b>") == "<b>#3 a</b>");
	assert(linker.link(null, SysTime.max, "<b>", "</b>") == "");
	assert(lookups == 3);
	// Commits can be in any encoding
	assert(linker.link("\xe9#1\xe9") == "\xe9" ~ ISSUE ~ "\xe9");
	// Older than what has the number
	assert(linker.link("#1", SysTime.fromUnixTime(100)) == ISSUE);
	assert(linker.link("#1", SysTime.fromUnixTime(99)) == "#1");
	assert(new Linker(null).link("<#1") == "&lt;#1");
}

private:

/// Reference like "#12" or "!12" at an index of text, or null if there is none.
string referenceAt(string text, size_t at)
{
	import std.typecons : Yes;
	import std.uni : isAlphaNum;
	import std.utf : decodeBack, decodeFront;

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
		string rest = text[0 .. at];
		dchar before = decodeBack!(Yes.useReplacementDchar)(rest);
		if (isAlphaNum(before) || "_#!&/".canFind(before))
			return null;
	}
	if (end < text.length)
	{
		string rest = text[end .. $];
		dchar after = decodeFront!(Yes.useReplacementDchar)(rest);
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
