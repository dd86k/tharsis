/// Which changeset each line of a file comes from.
module tharsis.blame;

import tharsis.git;
import tharsis.html : Html;
import tharsis.linker : Linker;
import tharsis.parts : anchor, commitUrl, fileUrl, putAge, Target;
import tharsis.query : Ending, GitQuery, QUERY_SECONDS, Turns;

/// Most output to take from git, which is held in memory.
private enum size_t OUTPUT_MAX = 8 * 1024 * 1024;
/// Those running at once. More wait for their turn.
private shared Turns turns = Turns(4);

/// Look for where the lines of the file at path come from.
GitQuery startBlame(Repository repo, ObjectId commit, TreePath path)
{
	return new GitQuery(&turns, "git blame in " ~ repo.name, OUTPUT_MAX, () => repo.blame(commit, path));
}

/// Write the lines of a file with the changesets that query found for them. Their messages get
/// the links of linker.
void putBlame(ref Html html, Linker linker, ref const Repository repo, const GitQuery query, string content)
{
	final switch (query.ending)
	{
	case Ending.complete:
		break;
	case Ending.full:
		html.put(`<p class="notice">This file has too many changes to find all of them.</p>`);
		break;
	case Ending.late:
		html.putf!`<p class="notice">Stopped after %d seconds, so the oldest changes are missing.</p>`(QUERY_SECONDS);
		break;
	case Ending.busy:
		html.put(`<p class="notice error" role="alert">Too many files are being blamed. Try again in a moment.</p>`);
		return;
	case Ending.failed:
		html.put(`<p class="notice error" role="alert">The blame failed.</p>`);
		return;
	}

	Blame[] all = parseBlame(query.output);
	html.put(`<div class="scroll"><table class="code blame">`);
	size_t number = 1;
	while (content.length)
	{
		while (all.length && all[0].line < number)
			all = all[1 .. $];
		bool known = all.length && all[0].line == number;
		// Lines still to be found come up to the next known ones
		size_t count = known ? all[0].count : all.length ? all[0].line - number : size_t.max;
		// Has to be known before the first row
		string[] lines;
		while (content.length && lines.length < count)
			lines ~= cut(content, '\n');
		html.put(`<tbody>`);
		foreach (size_t i, string line; lines)
		{
			html.putf!`<tr id="L%d">`(number);
			if (i == 0)
			{
				html.putf!`<td class="origin" rowspan="%d">`(lines.length);
				if (known)
					putOrigin(html, linker, repo, all[0], lines.length > 1);
				html.put(`</td>`);
			}
			html.putf!`<td class="line"><a href="#L%d">%d</a></td><td>%s</td></tr>`(number, number, line);
			number++;
		}
		html.put(`</tbody>`);
	}
	html.put(`</table></div>`);
}
version (Posix) unittest
{
	import core.thread : Thread;
	import core.time : MonoTime, msecs;
	import std.algorithm.searching : canFind, count;
	import std.stdio : File;
	import tharsis.stream : ProcessStream;

	enum A = "0123456789012345678901234567890123456789";
	/// Page for what a script finds, given up on once it wrote something if late.
	string put(string script, bool late = false)
	{
		Repository repo = Repository("a", null);
		GitQuery query = new GitQuery(&turns, "test", OUTPUT_MAX,
			() => new ProcessStream(["sh", "-c", script], File("/dev/null")));
		while (query.advance() == false)
		{
			if (late && query.output.length)
				query.limit = MonoTime.currTime;
			Thread.sleep(1.msecs);
		}
		Html html;
		putBlame(html, new Linker(null), repo, query, "one\n<two>\nthree\nfour");
		return html.data;
	}
	string page = put(`printf '` ~ A ~ ` 2 2 2\nauthor <Eve>\nsummary Why\nfilename x\n'; exec sleep 60`, true);
	assert(page.canFind("Stopped after 10 seconds"));
	assert(page.canFind(`<tr id="L1"><td class="origin" rowspan="1"></td>`));
	assert(page.canFind(`<tr id="L2"><td class="origin" rowspan="2"><div><a class="hash" href="/repos/a/changeset/`));
	assert(page.canFind("&lt;Eve&gt;") && page.canFind("&lt;two&gt;"));
	assert(page.canFind(`<tr id="L4"><td class="origin" rowspan="1"></td>`));
	assert(page.count("<tr ") == 4);
	// More lines than the file has
	page = put(`printf '` ~ A ~ ` 1 1 90\nfilename x\n'`);
	assert(page.canFind(`rowspan="4"`) && page.count("<tr ") == 4 && page.canFind("notice") == false);
	page = put("exit 128");
	assert(page.canFind("The blame failed.") && page.canFind("<table") == false);
}

private:

/// Write what is known of the changeset that lines come from. Its subject needs room for two.
void putOrigin(ref Html html, Linker linker, ref const Repository repo, ref const Blame blame, bool roomy)
{
	string subject = blame.subject.length ? blame.subject : "(no message)";
	html.putf!`<div><a class="hash" href="%s" title="%s">%s</a> <span class="author">%s</span> `(
		commitUrl(repo, blame.commit, anchor(blame.path.toString())), subject, blame.commit.brief, blame.author);
	putAge(html, blame.time);
	if (blame.before.isNull == false)
		html.putf!(` <a href="%s" title="Blame before this changeset" `~
			`aria-label="Blame before this changeset">&laquo;</a>`)(
			fileUrl(repo, "blame", blame.before.get.toString(), blame.beforePath));
	html.put(`</div>`);
	if (roomy)
	{
		html.put(`<div class="muted">`);
		html.put(linker.link(subject, blame.committed));
		html.put(`</div>`);
	}
}
