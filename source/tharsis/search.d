/// Search through the files of a repository.
module tharsis.search;

import std.typecons : Nullable;
import tharsis.git;
import tharsis.html : Html;
import tharsis.parts : fileUrl, plural, Target;
import tharsis.query : Ending, GitQuery, QUERY_SECONDS, Turns;

/// Lines shown of each file, unless looking in only one.
enum size_t FILE_LINES = 10;
/// Lines shown in total.
enum size_t PAGE_LINES = 500;

/// Most output to take from git, which is held in memory.
private enum size_t OUTPUT_MAX = 1024 * 1024;
/// Searches running at once. More wait for their turn.
private shared Turns turns = Turns(4);

/// Look for wanted in the files at path, giving up to count lines of each.
GitQuery startSearch(Repository repo, ObjectId commit, SearchText wanted, bool matchCase, TreePath path, size_t count)
{
	return new GitQuery(&turns, "git grep in " ~ repo.name, OUTPUT_MAX,
		() => repo.grep(commit, wanted, matchCase, path, count));
}

/// Write what a search for wanted found. Each file has up to count lines, and one more
/// if there are others.
void putFindings(ref Html html, ref const Repository repo, Target target, const GitQuery search,
	SearchText wanted, bool matchCase, size_t count)
{
	import std.algorithm.comparison : min;

	Html list;
	size_t files, lines;
	bool full = search.ending == Ending.full;
	foreach (ref FileMatches file; parseMatches(search.output))
	{
		if (lines == PAGE_LINES)
		{
			full = true;
			break;
		}
		// Git can have paths that no page takes
		Nullable!TreePath path = TreePath.parse(file.path);
		if (path.isNull)
			continue;
		string url = fileUrl(repo, "files", target.name, path.get);
		bool more = file.lines.length > count;
		Match[] shown = file.lines[0 .. min($, count, PAGE_LINES - lines)];
		full = full || shown.length < min(file.lines.length, count) || (more && count == PAGE_LINES);
		files++;
		lines += shown.length;
		list.putf!(`<div class="panel"><h2 class="panel-title"><a href="%s">%s</a></h2>`~
			`<div class="scroll"><table class="code"><tbody>`)(url, file.path);
		foreach (ref Match match; shown)
		{
			list.putf!`<tr><td class="line"><a href="%s#L%d">%d</a></td><td>`(url, match.line, match.line);
			putMarked(list, match.text, wanted.toString(), matchCase);
			list.put(`</td></tr>`);
		}
		list.put(`</tbody></table></div>`);
		if (more && count < PAGE_LINES)
			list.putf!`<p class="panel-body"><a href="%s">More in this file &raquo;</a></p>`(
				searchUrl(repo, target.name, path.get, wanted, matchCase));
		list.put(`</div>`);
	}

	final switch (search.ending)
	{
	case Ending.complete:
	case Ending.full:
		if (full)
			html.put(`<p class="notice">There is more than fits here. Try a longer text, or a single folder.</p>`);
		break;
	case Ending.late:
		html.putf!`<p class="notice">Stopped after %d seconds, so not all files were searched.</p>`(QUERY_SECONDS);
		break;
	case Ending.busy:
		html.put(`<p class="notice error" role="alert">Too many searches are running. Try again in a moment.</p>`);
		return;
	case Ending.failed:
		html.put(`<p class="notice error" role="alert">The search failed.</p>`);
		return;
	}
	if (lines)
		html.putf!`<p>Showing %s in %s.</p>`(plural(lines, "line"), plural(files, "file"));
	else if (search.ending == Ending.complete)
		html.put(`<p>Nothing found.</p>`);
	html.put(list.data);
}

version (Posix) unittest
{
	import core.thread : Thread;
	import core.time : MonoTime, msecs;
	import std.algorithm.searching : canFind, count;
	import std.stdio : File;
	import tharsis.stream : ProcessStream;

	/// Page for what a script finds, given up on once it wrote something if late.
	string put(string script, bool late = false)
	{
		Repository repo = Repository("a", null);
		GitQuery search = new GitQuery(&turns, "test", OUTPUT_MAX,
			() => new ProcessStream(["sh", "-c", script], File("/dev/null")));
		while (search.advance() == false)
		{
			if (late && search.output.length)
				search.limit = MonoTime.currTime;
			Thread.sleep(1.msecs);
		}
		Html html;
		putFindings(html, repo, Target("main"), search, SearchText.parse("x").get, false, FILE_LINES);
		return html.data;
	}
	string page = put(`printf 'c:a.d\0001\000x\n'; exec sleep 60`, true);
	assert(page.canFind("Stopped after 10 seconds") && page.canFind("Showing 1 line in 1 file."));
	assert(page.canFind(`files?at=main&amp;path=a.d#L1">1</a></td><td><mark>x</mark></td>`));
	assert(put("exit 1").canFind("Nothing found."));
	page = put("exit 128");
	assert(page.canFind("The search failed.") && page.canFind("Nothing found.") == false);
	// Git gives one more line of each file than there is place for
	page = put(`for i in $(seq 60); do for j in 1 2 3 4 5 6 7 8 9 10 11; do printf "c:$i\000$j\000x\n"; done; done`);
	assert(page.canFind("There is more than fits here.") && page.canFind("Showing 500 lines in 50 files."));
	assert(page.count("More in this file") == 50 && page.canFind("#L11") == false);
	// Such as from a repository made by hand
	assert(put(`printf 'c:../a\0001\000x\n'`).canFind("Nothing found."));
}

/// URL of a search in what is at path.
string searchUrl(ref const Repository repo, string at, TreePath path, SearchText wanted, bool matchCase)
{
	import tharsis.html : encodeUrl;
	return fileUrl(repo, "search", at, path) ~ "&q=" ~ encodeUrl(wanted.toString()) ~ (matchCase ? "&case=on" : null);
}

private:

/// Write a line with what was searched for marked. Long ones only have the part around
/// the first mark.
void putMarked(ref Html html, string line, string wanted, bool matchCase)
{
	import std.algorithm.comparison : min;
	import std.string : indexOf;

	/// Bytes shown before and after the first mark of a long line.
	enum size_t BEFORE = 100, AFTER = 300;

	/// True if the character at a position starts before it.
	bool splits(size_t at)
	{
		return at < line.length && (line[at] & 0xc0) == 0x80;
	}
	if (line.length && line[$ - 1] == '\r')
		line = line[0 .. $ - 1];
	string text = matchCase ? line : foldCase(line);
	if (matchCase == false)
		wanted = foldCase(wanted);
	ptrdiff_t first = text.indexOf(wanted);
	size_t mark = first < 0 ? 0 : first;
	size_t at = mark > BEFORE ? mark - BEFORE : 0;
	size_t end = min(line.length, mark + wanted.length + AFTER);
	while (at < mark && splits(at))
		at++;
	while (splits(end))
		end++;

	if (at)
		html.put(`<span class="muted">&hellip;</span>`);
	while (first >= 0)
	{
		ptrdiff_t next = text[at .. end].indexOf(wanted);
		if (next < 0)
			break;
		html.putf!`%s<mark>%s</mark>`(line[at .. at + next], line[at + next .. at + next + wanted.length]);
		at += next + wanted.length;
	}
	html.putf!"%s"(line[at .. end]);
	if (end < line.length)
		html.put(`<span class="muted">&hellip;</span>`);
}
unittest
{
	import std.array : replicate;

	string put(string line, string wanted, bool matchCase = false)
	{
		Html html;
		putMarked(html, line, wanted, matchCase);
		return html.data;
	}
	assert(put("a <b> A\r", "a") == "<mark>a</mark> &lt;b&gt; <mark>A</mark>");
	assert(put("a <b> A", "A", true) == "a &lt;b&gt; <mark>A</mark>");
	assert(put("aaa", "aa") == "<mark>aa</mark>a");
	assert(put("caf\xe9", "\xe9") == "caf<mark>\xe9</mark>");
	// Git cut it before what was found
	assert(put("ab", "c") == "ab");
	enum CUT = `<span class="muted">&hellip;</span>`;
	assert(put("é".replicate(200) ~ "x" ~ "é".replicate(200), "X") ==
		CUT ~ "é".replicate(50) ~ "<mark>x</mark>" ~ "é".replicate(150) ~ CUT);
	assert(put("aé".replicate(200) ~ "x", "x") == CUT ~ "aé".replicate(33) ~ "<mark>x</mark>");
}

/// Text with ASCII letters in lower case, and of the same length.
string foldCase(string text)
{
	import std.ascii : toLower;
	char[] folded = text.dup;
	foreach (ref char c; folded)
		c = toLower(c);
	return cast(string)folded;
}
