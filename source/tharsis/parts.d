/// What repository pages are made of.
module tharsis.parts;

import std.conv : ConvException, text, to;
import std.datetime.systime : Clock, SysTime;
import std.typecons : Nullable;
import ddhttpd;
import ddlogger;
import tharsis.accounts : AccountStore;
import tharsis.git;
import tharsis.graph : layoutGraph, putGraph;
import tharsis.html : encodeUrl, Html;
import tharsis.limits : VisitorLimits;
import tharsis.linker : Linker;
import tharsis.markdown : renderMarkdown;
import tharsis.web : Viewer;

/// Commits per changelog page.
enum PAGE_SIZE = 50;
/// Highest changelog page.
enum PAGE_MAX = 1_000_000;
/// Biggest file shown in a page.
enum VIEW_LIMIT = 1024 * 1024;
/// Biggest patch shown.
enum DIFF_LIMIT = 1024 * 1024;

/// Media type of images that are also text.
enum SVG = "image/svg+xml";

/// Tabs of a repository.
enum Tab { summary, changelog, files, search, refs, releases, issues, pulls, settings }

/// Revision being looked at.
struct Target
{
	/// Name as asked, or the current branch.
	string name;
	ObjectId commit;
}

//
// Request arguments
//

/// Revision called name. Throws a 404 if there is none.
Target parseTarget(ref const Repository repo, string name)
{
	Nullable!RevisionName revision = RevisionName.parse(name);
	if (revision.isNull == false)
	{
		Nullable!ObjectId commit = repo.resolve(revision.get);
		if (commit.isNull == false)
			return Target(name, commit.get);
	}
	throw new HTTPServerException(HTTPStatus.notFound, "Revision not found");
}

/// Revision in an argument, HEAD by default, or null for an empty repository.
Nullable!Target findTarget(ref HTTPRequest req, ref const Repository repo, string argument = "at")
{
	string at = req.query(argument);
	if (at.length)
		return Nullable!Target(parseTarget(repo, at));
	Nullable!ObjectId head = repo.resolve(RevisionName.parse("HEAD").get);
	if (head.isNull)
		return Nullable!Target();
	return Nullable!Target(Target(repo.headName(), head.get));
}

/// Path in the "path" argument. Throws a 404 if it is malformed.
TreePath findPath(ref HTTPRequest req)
{
	Nullable!TreePath path = TreePath.parse(req.query("path"));
	if (path.isNull)
		throw new HTTPServerException(HTTPStatus.notFound, "File not found");
	return path.get;
}

/// Entry at path. Throws a 404 if there is none.
TreeEntry findEntry(ref const Repository repo, Target target, TreePath path)
{
	Nullable!TreeEntry entry = repo.entry(target.commit, path);
	if (entry.isNull)
		throw new HTTPServerException(HTTPStatus.notFound, "File not found");
	return entry.get;
}

/// Page in the "page" argument, from 1. Throws a 400 if it is not one.
size_t pageNumber(ref HTTPRequest req)
{
	string page = req.query("page");
	if (page.length == 0)
		return 1;
	try
	{
		size_t number = page.to!size_t;
		if (number >= 1 && number <= PAGE_MAX)
			return number;
	}
	catch (ConvException) {}
	throw new HTTPServerException(HTTPStatus.badRequest, "Bad page number");
}

//
// URLs
//

/// URL of the repository summary.
string repoUrl(ref const Repository repo)
{
	return "/repos/" ~ encodeUrl(repo.name);
}

/// URL of a page in the repository.
string pageUrl(ref const Repository repo, string page)
{
	return repoUrl(repo) ~ "/" ~ page;
}

/// URL of a page about path at a revision.
string fileUrl(ref const Repository repo, string page, string at, TreePath path)
{
	string url = pageUrl(repo, page) ~ "?at=" ~ encodeUrl(at);
	return path.isRoot ? url : url ~ "&path=" ~ encodeUrl(path.toString());
}

/// URL to download all files at a revision.
string archiveUrl(ref const Repository repo, string at, ArchiveFormat format)
{
	return fileUrl(repo, "archive", at, TreePath()) ~ "&format=" ~ format;
}

/// URL of a commit, at the element called place unless null.
string commitUrl(ref const Repository repo, ref const ObjectId id, string place = null)
{
	return text(pageUrl(repo, "changeset/"), id.toString(), place ? "#" : null, place);
}

/// URL comparing two revisions.
string compareUrl(ref const Repository repo, string from, string into)
{
	return pageUrl(repo, "compare") ~ "?from=" ~ encodeUrl(from) ~ "&into=" ~ encodeUrl(into);
}

/// Element ID for the changes of a file.
// NOTE: Comments find their file by it, so nobody may be able to make two alike
string anchor(string path)
{
	import std.digest : LetterCase, toHexString;
	import std.digest.sha : sha256Of;
	return "file-" ~ sha256Of(path).toHexString!(LetterCase.lower)[0 .. 24].idup;
}

//
// Page parts
//

/// Begin a page with the repository bar. Tabs stay on the revision at, if any.
Html startPage(ref const Viewer viewer, AccountStore accounts, const VisitorLimits limits,
	ref const Repository repo, Tab current, string at)
{
	Html html;
	string query = at.length ? "?at=" ~ encodeUrl(at) : null;
	html.put(`<nav class="context" aria-label="Repository"><span class="repo">`);
	string name = repo.name;
	if (viewer.accounts)
	{
		string owner = cut(name, '/');
		html.putf!`<a href="/repos/%s">%s</a> / `(encodeUrl(owner), owner);
	}
	html.putf!`<a href="%s">%s</a></span><ul>`(repoUrl(repo), name);

	void tab(Tab id, string url, string label)
	{
		if (id == current)
			html.putf!`<li><a class="active" aria-current="page" href="%s">%s</a></li>`(url, label);
		else
			html.putf!`<li><a href="%s">%s</a></li>`(url, label);
	}
	tab(Tab.summary, repoUrl(repo), "Summary");
	tab(Tab.changelog, pageUrl(repo, "changelog") ~ query, "Changelog");
	tab(Tab.files, pageUrl(repo, "files") ~ query, "Files");
	if (limits.canSearch(viewer))
		tab(Tab.search, pageUrl(repo, "search") ~ query, "Search");
	tab(Tab.refs, pageUrl(repo, "refs"), "Branches & Tags");
	if (viewer.accounts)
	{
		tab(Tab.releases, pageUrl(repo, "releases"), "Releases");
		if (accounts.hasIssues(repo.name))
			tab(Tab.issues, pageUrl(repo, "issues"), "Issues");
		tab(Tab.pulls, pageUrl(repo, "pulls"), "Pull Requests");
	}
	if (viewer.manages(repo.name))
		tab(Tab.settings, pageUrl(repo, "settings"), "Settings");
	html.put(`</ul></nav><main class="wide">`);
	return html;
}

/// Write the notice for a current branch without commits, and end the page.
void putEmpty(ref Html html, string branch)
{
	html.putf!`<p class="notice">There are no changesets on %s yet.</p></main>`(branch);
}

/// Write how to push to the empty repository at url. Nothing if url is null, or
/// if branch comes from elsewhere and could trick a shell.
void putFirstPush(ref Html html, string url, string branch)
{
	if (url is null || BranchName.parse(branch).isNull)
		return;
	html.putf!(`<div class="panel"><h2 class="panel-title">First push</h2><div class="panel-body">`~
		`<p>With a repository you already have:</p>`~
		`<pre>git remote add origin %s`~"\n"~`git push -u origin HEAD:%s</pre>`~
		`<p>Or starting from nothing, to commit and push from there:</p>`~
		`<pre>git clone %s</pre></div></div>`)(url, branch, url);
}

/// Write a time as an age, with the date as tooltip.
void putAge(ref Html html, SysTime time)
{
	string date = time.toISOExtString();
	html.putf!`<time datetime="%s" title="%s">%s</time>`(date, date,
		formatAge(Clock.currTime.toUnixTime - time.toUnixTime));
}

/// Write a short hash linking to its commit, at the element called place unless null.
void putHash(ref Html html, ref const Repository repo, ref const ObjectId id, string place = null)
{
	html.putf!`<a class="hash" href="%s">%s</a>`(commitUrl(repo, id, place), id.brief);
}

/// Write a branch or tag label linking to its changelog.
void putLabel(ref Html html, ref const Repository repo, ref const Ref item)
{
	html.putf!`<a class="label %s" href="%s?at=%s">%s</a>`(
		item.kind == Ref.Kind.tag ? "tag" : "branch",
		pageUrl(repo, "changelog"), encodeUrl(item.name), item.name);
}

/// Write links to download all files at a revision.
void putArchives(ref Html html, ref const Repository repo, string at)
{
	html.putf!(`<a href="%s">.tar.gz</a> &middot; <a href="%s">.zip</a>`)(
		archiveUrl(repo, at, ArchiveFormat.tarGz), archiveUrl(repo, at, ArchiveFormat.zip));
}

/// Write a table of repositories. Without accounts, none are marked private.
void putRepositories(ref Html html, AccountStore accounts, Repository[] repos)
{
	import std.parallelism : parallel;

	static struct Row
	{
		string description;
		Commit[] tip;
		bool failed;
	}
	Row[] rows = new Row[](repos.length);
	foreach (size_t i, ref Row row; parallel(rows, 1))
	{
		try
		{
			row.description = repos[i].description();
			Nullable!ObjectId head = repos[i].resolve(RevisionName.parse("HEAD").get);
			if (head.isNull == false)
				row.tip = repos[i].log(head.get, 1);
		}
		catch (Exception ex)
		{
			logWarning("Cannot read %s: %s", repos[i].name, ex.msg);
			row.failed = true;
		}
	}

	html.put(`<div class="scroll"><table class="list"><thead><tr><th>Name</th>`~
		`<th>Description</th><th>Last Change</th><th>Tip</th></tr></thead><tbody>`);
	foreach (size_t i, ref Row row; rows)
	{
		html.putf!`<tr><td><a class="repo" href="%s">%s</a>`(repoUrl(repos[i]), repos[i].name);
		if (accounts && accounts.isPublic(repos[i].name) == false)
			html.put(` <span class="label private">private</span>`);
		html.putf!`</td><td>%s</td>`(row.description);
		if (row.tip.length)
		{
			html.put(`<td class="nowrap">`);
			putAge(html, row.tip[0].time);
			html.put(`</td><td class="clip">`);
			putHash(html, repos[i], row.tip[0].id);
			html.putf!` %s</td></tr>`(row.tip[0].subject);
		}
		else
			html.putf!`<td></td><td class="muted">%s</td></tr>`(
				row.failed ? "Cannot be read" : "No changesets yet");
	}
	html.put(`</tbody></table></div>`);
}

/// Write a table of commits, with or without their graph. Links go to the element called
/// place in the page of each, unless null. Their messages get the links of linker.
void putCommits(ref Html html, Linker linker, ref const Repository repo, Commit[] commits,
	Ref[] refs, bool graph, string place = null)
{
	html.put(`<div class="scroll"><table class="list commits"><thead><tr>`);
	if (graph)
		html.put(`<th>Graph</th>`);
	html.put(`<th>Changeset</th><th>Message</th><th>Author</th><th>Age</th></tr></thead><tbody>`);
	foreach (size_t i, ref Commit commit; commits)
	{
		html.put(`<tr>`);
		if (graph && i == 0)
		{
			html.putf!`<td class="graph" rowspan="%d"><div>`(commits.length);
			putGraph(html, layoutGraph(commits));
			html.put(`</div></td>`);
		}
		html.put(`<td>`);
		putHash(html, repo, commit.id, place);
		html.put(`</td><td class="clip">`);
		foreach (ref Ref item; refs)
			if (item.commit == commit.id)
				putLabel(html, repo, item);
		Html opening;
		opening.putf!`<a class="subject" href="%s">`(commitUrl(repo, commit.id, place));
		html.put(linker.link(commit.subject.length ? commit.subject : "(no message)", commit.committed,
			opening.data, "</a>"));
		html.putf!`</td><td class="author">%s</td><td>`(commit.author);
		putAge(html, commit.time);
		html.put(`</td></tr>`);
	}
	html.put(`</tbody></table></div>`);
}

/// Write a form to show path at another branch or tag.
void putSwitcher(ref Html html, string url, Ref[] refs, string current, TreePath path)
{
	html.putf!`<form class="tools" action="%s">`(url);
	if (path.isRoot == false)
		html.putf!`<input type="hidden" name="path" value="%s">`(path.toString());
	html.put(`<select name="at" aria-label="Branch or tag">`);
	putRefOptions(html, refs, current);
	html.put(`</select> <button class="button">Switch</button></form>`);
}

/// Write the options of a list to choose a branch or tag from. Without a current
/// one, nothing is chosen.
void putRefOptions(ref Html html, Ref[] refs, string current)
{
	bool listed;
	foreach (ref Ref item; refs)
		if (item.name == current)
			listed = true;
	if (current is null)
		html.put(`<option value="" selected>Choose one</option>`);
	else if (listed == false)
		html.putf!`<option selected>%s</option>`(current);

	void group(Ref.Kind kind, string label)
	{
		html.putf!`<optgroup label="%s">`(label);
		foreach (ref Ref item; refs)
		{
			if (item.kind != kind)
				continue;
			if (item.name == current)
				html.putf!`<option selected>%s</option>`(item.name);
			else
				html.putf!`<option>%s</option>`(item.name);
		}
		html.put(`</optgroup>`);
	}
	group(Ref.Kind.branch, "Branches");
	group(Ref.Kind.tag, "Tags");
}

/// Write the branches among refs as options, with prefix before their values, and
/// label before what is shown.
void putBranchOptions(ref Html html, Ref[] refs, string prefix, string label, string current)
{
	foreach (ref Ref item; refs)
	{
		if (item.kind != Ref.Kind.branch)
			continue;
		html.putf!`<option value="%s%s"`(prefix, item.path);
		html.put(item.path == current ? ` selected>` : `>`);
		html.putf!`%s%s</option>`(label, item.path);
	}
}

/// Write path as links to each directory.
void putBreadcrumbs(ref Html html, ref const Repository repo, Target target, TreePath path)
{
	html.putf!`<a href="%s">%s</a>`(
		fileUrl(repo, "files", target.name, TreePath()), repo.name);
	TreePath walked;
	string rest = path.toString();
	while (rest.length)
	{
		string segment = cut(rest, '/');
		walked = walked.child(segment);
		html.putf!` / <a href="%s">%s</a>`(
			fileUrl(repo, "files", target.name, walked), segment);
	}
}

/// Write a table of directory entries.
void putDirectory(ref Html html, ref const Repository repo, Target target,
	TreePath path, TreeEntry[] entries)
{
	html.put(`<div class="scroll"><table class="list"><thead><tr><th>Name</th>`~
		`<th class="number">Size</th></tr></thead><tbody>`);
	if (path.isRoot == false)
		html.putf!`<tr><td><a class="directory" href="%s">..</a></td><td></td></tr>`(
			fileUrl(repo, "files", target.name, path.parent));
	foreach (ref TreeEntry entry; entries)
	{
		string kind = entry.kind.to!string;
		html.putf!(`<tr><td><svg class="icon" viewBox="0 0 16 16" aria-hidden="true">`~
			`<use href="/icons.svg#%s"/></svg> <a class="%s" href="%s">%s</a>`)(kind, kind,
			fileUrl(repo, "files", target.name, path.child(entry.name)), entry.name);
		if (entry.kind == TreeEntry.Kind.submodule)
			html.putf!` <span class="muted">@ %s</span>`(entry.id.brief);
		html.putf!`</td><td class="number">%s</td></tr>`(
			entry.kind == TreeEntry.Kind.file ? formatSize(entry.size) : "");
	}
	html.put(`</tbody></table></div>`);
}

/// Write a file with line numbers, or whatever can be shown of it.
void putFile(ref Html html, ref const Repository repo, Target target,
	TreePath path, TreeEntry entry)
{
	string raw = fileUrl(repo, "raw", target.name, path);
	html.putf!`<p class="panel-body bar">%s <a class="button" href="%s">Raw</a>`(
		formatSize(entry.size), raw);
	if (target.name != target.commit.toString())
		html.putf!` <a class="button" href="%s">Permalink</a>`(
			fileUrl(repo, "files", target.commit.toString(), path));
	html.put(`</p>`);

	string image = imageType(path.name);
	if (entry.kind == TreeEntry.Kind.file && image && image != SVG)
	{
		html.putf!`<p class="panel-body"><img src="%s" alt="%s"></p>`(raw, path.name);
		return;
	}
	if (entry.size > VIEW_LIMIT)
	{
		html.put(`<p class="panel-body">This file is too big to show.</p>`);
		return;
	}
	string content = repo.blob(entry.id);
	if (entry.kind == TreeEntry.Kind.symlink)
	{
		html.putf!`<p class="panel-body">Symbolic link to <code>%s</code></p>`(content);
		return;
	}
	if (isBinary(content))
	{
		html.put(`<p class="panel-body">This is a binary file.</p>`);
		return;
	}

	html.put(`<div class="scroll"><table class="code"><tbody>`);
	size_t number;
	while (content.length)
	{
		string line = cut(content, '\n');
		number++;
		html.putf!`<tr id="L%d"><td class="line"><a href="#L%d">%d</a></td><td>%s</td></tr>`(
			number, number, number, line);
	}
	html.put(`</tbody></table></div>`);
}

/// Write a readme, rendered if it is Markdown.
void putReadme(ref Html html, ref const Repository repo, string at, TreeEntry entry)
{
	string content = repo.blob(entry.id);
	if (isBinary(content))
		return;
	html.putf!`<div class="panel"><h2 class="panel-title"><a href="%s">%s</a></h2>`(
		fileUrl(repo, "files", at, TreePath().child(entry.name)), entry.name);
	if (isMarkdown(entry.name))
	{
		html.put(`<div class="panel-body markdown">`);
		html.put(renderMarkdown(content, (string page, TreePath path) => fileUrl(repo, page, at, path)));
		html.put(`</div></div>`);
	}
	else
		html.putf!`<pre class="panel-body readme">%s</pre></div>`(content);
}

/// What a branch has to offer to another.
struct Comparison
{
	/// Newest commit in common, or null if there is nothing to merge.
	Nullable!ObjectId base;
	Divergence counts;
}

/// Compare two revisions, and write a line about it.
Comparison putVerdict(ref Html html, ref const Repository repo, Target from, Target into)
{
	Comparison found;
	Nullable!ObjectId base = repo.mergeBase(from.commit, into.commit);
	if (base.isNull)
	{
		html.put(`<p class="panel-body">They have no history in common.</p>`);
		return found;
	}
	found.counts = repo.divergence(from.commit, into.commit);
	if (found.counts.ahead == 0)
	{
		html.putf!`<p class="panel-body">Nothing to merge, %s has all changesets of %s.</p>`(into.name, from.name);
		return found;
	}
	html.putf!`<p class="panel-body">%s is %s ahead of %s, and %d behind.</p>`(from.name,
		plural(found.counts.ahead, "changeset"), into.name, found.counts.behind);
	found.base = base;
	return found;
}

/// Write the panel of commits that lead from the base of a comparison to head.
void putNewCommits(ref Html html, Linker linker, ref const Repository repo, Comparison comparison, ObjectId head,
	Ref[] refs)
{
	html.put(`<div class="panel"><h2 class="panel-title">Changesets</h2>`);
	putCommits(html, linker, repo, repo.logMissing(head, comparison.base.get, PAGE_SIZE), refs, false);
	if (comparison.counts.ahead > PAGE_SIZE)
		html.putf!`<p class="panel-body muted">Only the newest %d are listed.</p>`(PAGE_SIZE);
	html.put(`</div>`);
}

/// Text telling what the changes of a comparison are based on, or null if obvious.
string baseNote(Comparison comparison)
{
	return comparison.counts.behind ?
		text("Compared with ", comparison.base.get.brief, ", the last changeset in common.") : null;
}

/// Write the files changed from the base of a comparison to head, and their changes.
void putNewChanges(ref Html html, ref const Repository repo, Comparison comparison, ObjectId head)
{
	putChanges(html, repo, Span(comparison.base, head), baseNote(comparison));
}

/// What a page adds to the lines of changes.
interface Margin
{
	/// True to let line numbers open the page again, with "on" being which one. Needs a
	/// form called "ask".
	bool canAsk();
	/// Write table rows below a line.
	void putBelow(ref Html html, ref const DiffFile file, ref const DiffLine line);
}

/// Write the files changed in span, with a note unless null, and their changes.
void putChanges(ref Html html, ref const Repository repo, Span span, string note)
{
	Diff diff = repo.diff(span, DIFF_LIMIT);
	putChanges(html, repo.stats(span), diff, note, null);
}

/// Write changed files, with a note unless null, and their changes along with margin.
void putChanges(ref Html html, FileStat[] stats, ref const Diff diff, string note, Margin margin)
{
	ulong added, deleted;
	foreach (ref FileStat stat; stats)
	{
		added += stat.added;
		deleted += stat.deleted;
	}
	html.putf!`<div class="panel"><h2 class="panel-title">%s changed, %d added, %d deleted</h2>`(
		plural(stats.length, "file"), added, deleted);
	if (note)
		html.putf!`<p class="panel-body muted">%s</p>`(note);
	html.put(`<div class="scroll"><table class="list"><tbody>`);
	foreach (ref FileStat stat; stats)
	{
		html.putf!`<tr><td><a href="#%s">%s</a>`(anchor(stat.path), stat.path);
		if (stat.oldPath)
			html.putf!` <span class="muted">from %s</span>`(stat.oldPath);
		if (stat.binary)
			html.put(`</td><td class="number muted" colspan="2">binary</td></tr>`);
		else
			html.putf!(`</td><td class="number plus">+%d</td>`~
				`<td class="number minus">-%d</td></tr>`)(stat.added, stat.deleted);
	}
	html.put(`</tbody></table></div></div>`);

	foreach (ref const DiffFile file; diff.files)
		putDiff(html, file, margin);
	if (diff.truncated)
		html.put(`<p class="notice">The diff is too big to show entirely.</p>`);
}

/// Write the changes to a file, along with margin unless null.
void putDiff(ref Html html, ref const DiffFile file, Margin margin)
{
	string id = anchor(file.path);
	html.putf!(`<details class="panel" id="%s" open><summary class="panel-title">%s</summary>`~
		`<div class="scroll"><table class="code"><tbody>`)(id, file.path);
	string asked = margin && margin.canAsk ? id : null;
	foreach (ref const DiffLine line; file.lines)
	{
		putDiffLine(html, line, asked);
		if (margin)
			margin.putBelow(html, file, line);
	}
	html.put(`</tbody></table></div></details>`);
}

/// Write a line of a patch. Its number is a button if asked is the anchor of a file.
void putDiffLine(ref Html html, ref const DiffLine line, string asked)
{
	/// Write the number that identifies the line.
	void number(string side, size_t number)
	{
		if (asked)
			html.putf!`<td class="line"><button form="ask" name="on" value="%s%d-%s">%d</button></td>`(
				side, number, asked, number);
		else
			html.putf!`<td class="line">%d</td>`(number);
	}
	final switch (line.kind)
	{
	case DiffLine.Kind.context:
		html.putf!`<tr><td class="line">%d</td>`(line.oldLine);
		number("n", line.newLine);
		html.putf!`<td> %s</td></tr>`(line.text);
		break;
	case DiffLine.Kind.added:
		html.put(`<tr class="add"><td class="line"></td>`);
		number("n", line.newLine);
		html.putf!`<td>+%s</td></tr>`(line.text);
		break;
	case DiffLine.Kind.deleted:
		html.put(`<tr class="del">`);
		number("o", line.oldLine);
		html.putf!`<td class="line"></td><td>-%s</td></tr>`(line.text);
		break;
	case DiffLine.Kind.hunk:
	case DiffLine.Kind.note:
		html.putf!`<tr class="hunk"><td class="line" colspan="2"></td><td>%s</td></tr>`(line.text);
		break;
	}
}

/// Write a table of the refs of a kind. Their messages get the links of linker. Calls putLinks,
/// unless null, to add more to each.
void putRefs(ref Html html, Linker linker, ref const Repository repo, Ref[] refs, Ref.Kind kind, string title,
	scope void delegate(ref const Ref) putLinks = null)
{
	string head = repo.headName();
	html.putf!`<div class="panel"><h1 class="panel-title">%s</h1>`(title);
	bool any;
	foreach (ref Ref item; refs)
	{
		if (item.kind != kind)
			continue;
		if (any == false)
			html.put(`<div class="scroll"><table class="list"><thead><tr><th>Name</th><th>Changeset</th>`~
				`<th>Message</th><th>Age</th><th></th></tr></thead><tbody>`);
		any = true;
		html.put(`<tr><td>`);
		putLabel(html, repo, item);
		html.put(`</td><td>`);
		putHash(html, repo, item.commit);
		html.put(`</td><td class="clip">`);
		html.put(linker.link(item.subject, item.time));
		html.put(`</td><td class="nowrap">`);
		putAge(html, item.time);
		html.putf!`</td><td class="nowrap"><a href="%s">Files</a>`(
			fileUrl(repo, "files", item.name, TreePath()));
		html.put(` &middot; `);
		putArchives(html, repo, item.name);
		if (item.name != head)
			html.putf!` &middot; <a href="%s">Compare</a>`(compareUrl(repo, item.name, head));
		if (putLinks)
			putLinks(item);
		html.put(`</td></tr>`);
	}
	html.put(any ? `</tbody></table></div></div>` : `<p class="panel-body">None yet.</p></div>`);
}

//
// Formatting
//

/// Count with a noun, like "2 files".
string plural(size_t count, string noun)
{
	return text(count, " ", noun, count == 1 ? "" : "s");
}

/// Text with malformed UTF-8 replaced.
string toText(string bytes)
{
	import std.encoding : sanitize;
	return sanitize(bytes);
}

/// Media type if name is an image browsers can show, or null.
string imageType(string name)
{
	import std.path : extension;
	import std.ascii : toLower;
	char[] ext = extension(name).dup;
	foreach (ref char c; ext)
		c = toLower(c);
	switch (ext)
	{
	case ".png":           return "image/png";
	case ".gif":           return "image/gif";
	case ".jpg", ".jpeg":  return "image/jpeg";
	case ".webp":          return "image/webp";
	case ".svg":           return SVG;
	default:               return null;
	}
}

/// True if content does not look like text, guessed like git does.
bool isBinary(string content)
{
	import std.algorithm.comparison : min;
	import std.string : indexOf;
	return content[0 .. min($, 8000)].indexOf('\0') >= 0;
}

/// Readme that can be shown among entries, Markdown if possible, or init if none.
TreeEntry findReadme(TreeEntry[] entries)
{
	import std.path : stripExtension;
	import std.uni : icmp;
	TreeEntry found;
	foreach (ref TreeEntry entry; entries)
	{
		if (entry.kind != TreeEntry.Kind.file || entry.size > VIEW_LIMIT ||
			icmp(toText(entry.name.stripExtension), "readme"))
			continue;
		if (isMarkdown(entry.name))
			return entry;
		if (found.name is null)
			found = entry;
	}
	return found;
}
unittest
{
	TreeEntry entry(string name)
	{
		return TreeEntry(TreeEntry.Kind.file, ObjectId(), 1, name);
	}
	assert(findReadme([entry("a"), entry("README"), entry("readme.txt"), entry("Readme.md")]).name == "Readme.md");
	assert(findReadme([entry("README"), entry("readme.txt")]).name == "README");
	assert(findReadme([entry("README.fr.md")]).name is null);
}

/// True if name is a Markdown file.
bool isMarkdown(string name)
{
	import std.path : extension;
	import std.uni : icmp;
	string ext = toText(extension(name));
	return icmp(ext, ".md") == 0 || icmp(ext, ".markdown") == 0;
}

/// Size in binary units, like "1.5 KiB".
string formatSize(ulong size)
{
	import std.format : format;
	static immutable string[] UNITS = ["KiB", "MiB", "GiB", "TiB"];
	if (size < 1024)
		return text(size, " B");
	double value = size / 1024.0;
	size_t unit;
	while (value >= 1024 && unit + 1 < UNITS.length)
	{
		value /= 1024;
		unit++;
	}
	return format!"%.1f %s"(value, UNITS[unit]);
}
unittest
{
	assert(formatSize(1023) == "1023 B");
	assert(formatSize(1536) == "1.5 KiB");
	assert(formatSize(3 * 1024 * 1024) == "3.0 MiB");
}

/// Age like "3 days ago", using the largest unit that fits.
string formatAge(long seconds)
{
	static struct Unit { long seconds; string name; }
	static immutable Unit[] UNITS = [
		Unit(365 * 86_400, "year"), Unit(30 * 86_400, "month"), Unit(86_400, "day"),
		Unit(3600, "hour"), Unit(60, "minute"),
	];
	if (seconds < 0)
		return "in the future";
	foreach (ref immutable Unit unit; UNITS)
	{
		long count = seconds / unit.seconds;
		if (count)
			return text(count, " ", unit.name, count == 1 ? " ago" : "s ago");
	}
	return "just now";
}
unittest
{
	assert(formatAge(-5) == "in the future");
	assert(formatAge(59) == "just now");
	assert(formatAge(60) == "1 minute ago");
	assert(formatAge(86_400 * 3) == "3 days ago");
	assert(formatAge(86_400 * 800) == "2 years ago");
}
