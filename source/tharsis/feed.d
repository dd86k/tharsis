/// Atom feeds of commits and tags.
module tharsis.feed;

import std.conv : text;
import std.datetime.systime : SysTime;
import std.typecons : Nullable;
import tharsis.git;
import tharsis.html : Html;
import tharsis.parts : anchor, commitUrl, fileUrl, pageUrl, Target, toText;

/// Media type of feeds.
enum ATOM = "application/atom+xml";

/// Most entries in a feed.
private enum FEED_SIZE = 50;

/// Feed of the commits of target that changed path, or all for the root. Has no entries if
/// target is null. site is the scheme and host for links.
string renderCommitFeed(string site, ref const Repository repo, Nullable!Target target, TreePath path)
{
	string title = path.isRoot ? repo.name ~ " changelog" : text(repo.name, "/", path, " history");
	if (target.isNull)
		return renderFeed(Feed(title, site ~ pageUrl(repo, "changelog.atom"), site ~ pageUrl(repo, "changelog"),
			repo.name));

	string at = target.get.name;
	Feed feed = Feed(text(title, " of ", at), site ~ fileUrl(repo, "changelog.atom", at, path),
		site ~ fileUrl(repo, "changelog", at, path), repo.name);
	string place = path.isRoot ? null : anchor(path.toString());
	foreach (ref Commit commit; repo.recent(target.get.commit, FEED_SIZE, path))
		feed.entries ~= Entry(site ~ commitUrl(repo, commit.id), site ~ commitUrl(repo, commit.id, place),
			commit.subject.length ? commit.subject : "(no message)", commit.author, commit.time, commit.committed,
			commit.message);
	return renderFeed(feed);
}

/// Feed of the newest tags. site is the scheme and host for links.
string renderTagFeed(string site, ref const Repository repo)
{
	Feed feed = Feed(repo.name ~ " tags", site ~ pageUrl(repo, "tags.atom"), site ~ pageUrl(repo, "refs"), repo.name);
	foreach (ref Ref item; repo.refs())
	{
		if (item.kind != Ref.Kind.tag)
			continue;
		if (feed.entries.length == FEED_SIZE)
			break;
		// The short name changes once a branch has the same
		string id = fileUrl(repo, "changelog", "refs/tags/" ~ item.path, TreePath());
		feed.entries ~= Entry(site ~ id, site ~ fileUrl(repo, "changelog", item.name, TreePath()), item.path, null,
			item.time, item.time, item.subject);
	}
	return renderFeed(feed);
}

/// Markup for the head element of a page, telling feed readers about the feed at url.
string feedLink(string url, string title)
{
	Html html;
	html.putf!`<link rel="alternate" type="%s" title="%s" href="%s">`(ATOM, title, url);
	return html.data;
}

private:

/// What a feed is made of. Text can have any bytes.
struct Feed
{
	string title;
	/// Address of the feed, also its ID.
	string url;
	/// Address of the page showing the same.
	string page;
	/// Author of entries without one.
	string author;
	/// Newest first.
	Entry[] entries;
}

/// Entry of a feed.
struct Entry
{
	/// Address that never changes, as readers show entries with another ID as new.
	string id;
	string url;
	string title;
	/// Null for the one of the feed.
	string author;
	SysTime published;
	SysTime updated;
	/// Plain text.
	string content;
}

/// Feed as XML.
string renderFeed(Feed feed)
{
	import std.algorithm.comparison : max;
	import std.datetime.timezone : UTC;

	// Has to be there even without entries
	SysTime updated = SysTime.fromUnixTime(0, UTC());
	foreach (ref Entry entry; feed.entries)
		updated = max(updated, entry.updated);

	Html xml;
	xml.put(`<?xml version="1.0" encoding="utf-8"?>`~"\n"~`<feed xmlns="http://www.w3.org/2005/Atom">`~"\n");
	xml.putf!(`<id>%s</id><title>%s</title><updated>%s</updated><author><name>%s</name></author>`~
		`<link rel="self" type="%s" href="%s"/><link rel="alternate" type="text/html" href="%s"/>`~"\n")(
		feed.url, xmlText(feed.title), updated.toISOExtString(), xmlText(feed.author), ATOM, feed.url, feed.page);
	foreach (ref Entry entry; feed.entries)
	{
		xml.putf!(`<entry><id>%s</id><title>%s</title><published>%s</published><updated>%s</updated>`~
			`<link rel="alternate" type="text/html" href="%s"/>`)(entry.id, xmlText(entry.title),
			entry.published.toISOExtString(), entry.updated.toISOExtString(), entry.url);
		if (entry.author)
			xml.putf!`<author><name>%s</name></author>`(xmlText(entry.author));
		// Readers join the lines of plain text
		Html content;
		content.putf!`<pre>%s</pre>`(xmlText(entry.content));
		xml.putf!(`<content type="html">%s</content></entry>`~"\n")(content.data);
	}
	xml.put("</feed>\n");
	return xml.data;
}
unittest
{
	import std.algorithm.searching : canFind;
	import std.datetime.timezone : UTC;

	SysTime time(long unix) { return SysTime.fromUnixTime(unix, UTC()); }
	Feed feed = Feed("a & b", "http://a/f?x=1&y=2", "http://a/", "a");
	assert(renderFeed(feed).canFind("<updated>1970-01-01T00:00:00Z</updated>"));
	feed.entries = [Entry("1", "u", "<b>", "Eve", time(0), time(60), "a\n<i>"),
		Entry("2", "u", "x", null, time(0), time(120))];
	string xml = renderFeed(feed);
	assert(xml.canFind("<title>a &amp; b</title><updated>1970-01-01T00:02:00Z</updated>"));
	assert(xml.canFind(`href="http://a/f?x=1&amp;y=2"/>`));
	assert(xml.canFind("<title>&lt;b&gt;</title><published>1970-01-01T00:00:00Z</published>"~
		"<updated>1970-01-01T00:01:00Z</updated>"));
	assert(xml.canFind("&lt;pre&gt;a\n&amp;lt;i&amp;gt;&lt;/pre&gt;"));
}

/// Text with what XML cannot have replaced, even escaped. A single one breaks the whole feed.
string xmlText(string bytes)
{
	import std.array : Appender;
	import std.utf : byDchar, replacementDchar;

	Appender!string result;
	// Alone, byDchar drops what follows a malformed byte
	foreach (dchar c; toText(bytes).byDchar)
	{
		bool allowed = c >= ' ' ? c != 0xFFFE && c != 0xFFFF : c == '\t' || c == '\n' || c == '\r';
		result.put(allowed ? c : replacementDchar);
	}
	return result.data;
}
unittest
{
	assert(xmlText("a\t\r\n\u00e9\U0001F600") == "a\t\r\n\u00e9\U0001F600");
	assert(xmlText("\x1b[1m\0") == "\uFFFD[1m\uFFFD");
	assert(xmlText("caf\xe9 \uFFFF") == "caf\uFFFD \uFFFD");
	assert(xmlText(null).length == 0);
}
