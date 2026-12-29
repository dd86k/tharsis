/// Comments on the lines of a pull request.
///
/// A thread belongs to a line in a commit. After a push it follows that line to the
/// new commit, or stays behind as outdated if the line changed.
module tharsis.discussion;

import std.conv : ConvException, text, to;
import std.typecons : Nullable, nullable;
import tharsis.git;
import tharsis.html : Html;
import tharsis.markdown : renderMarkdown;
import tharsis.parts;
import tharsis.pulls;
import tharsis.references : References;
import tharsis.web : putNotices;

/// Shown when a title is not acceptable.
enum TITLE_RULE = text("The title has to be a line of up to ", Title.LENGTH_MAX, " characters.");
/// Shown when a description or comment is not acceptable.
enum REMARK_RULE = "This text is too long.";
/// Shown below the field for a description or comment.
enum MARKDOWN_HINT = "Can have Markdown. Write #1 for an issue, or !1 for a pull request.";

/// Line number that someone picked, like "n12-file-0123456789ab". Starts with "o"
/// when it is from before the changes.
struct Spot
{
	Side side;
	size_t line;
	/// Anchor of the file.
	string file;

	/// Spot from text, or null if it is not one.
	static Nullable!Spot parse(string text)
	{
		string number = cut(text, '-');
		if (number.length < 2 || (number[0] != 'n' && number[0] != 'o') || text.length == 0)
			return Nullable!Spot();
		try
			return nullable(Spot(number[0] == 'n' ? Side.after : Side.before, number[1 .. $].to!size_t, text));
		catch (ConvException)
			return Nullable!Spot();
	}

	///
	string toString() const
	{
		return text(side == Side.after ? "n" : "o", line, "-", file);
	}
}
unittest
{
	Spot spot = Spot.parse("o12-file-ab").get;
	assert(spot == Spot(Side.before, 12, "file-ab") && spot.toString() == "o12-file-ab");
	foreach (string bad; [null, "n", "n1", "n-file", "x1-file", "n1x-file", "n-1-file", "n99999999999999999999-f"])
		assert(Spot.parse(bad).isNull, bad);
}

/// Comment being written, shown again when it cannot be added.
struct Draft
{
	/// Line it is about, if any.
	Nullable!Spot spot;
	/// Thread it answers, or 0.
	long thread;
	string text;
	/// Why it cannot be added, or null.
	string error;
}

/// Line of changes found for a spot.
struct Found
{
	Place place;
	/// The line and some before it, see packLines.
	string excerpt;
}

/// Line of the changes of pull at spot, or null if they do not have it.
Nullable!Found findLine(ref const Diff diff, ref const Pull pull, Spot spot)
{
	foreach (ref const DiffFile file; diff.files)
	{
		if (anchor(file.path) != spot.file)
			continue;
		foreach (size_t i, ref const DiffLine line; file.lines)
		{
			Place place;
			if (locate(file, line, pull, place) && place.side == spot.side && place.line == spot.line)
				return nullable(Found(place, packLines(excerpt(file.lines, i))));
		}
	}
	return Nullable!Found();
}

/// Move the threads of pull to its current commits, after these changed.
void followLines(PullStore pulls, ref const Repository repo, ref const Pull pull)
{
	PullThread[][ObjectId][Side.max + 1] left;
	foreach (ref PullThread thread; pulls.threads(pull.id))
		if (thread.place.commit != pull.commit(thread.place.side))
			left[thread.place.side][thread.place.commit] ~= thread;
	foreach (size_t side, PullThread[][ObjectId] commits; left)
		foreach (ObjectId from, PullThread[] threads; commits)
		{
			ObjectId to = pull.commit(cast(Side)side);
			string[] paths;
			foreach (ref PullThread thread; threads)
				paths ~= thread.place.path;
			LineMap map;
			try
				map = repo.follow(from, to, paths);
			catch (GitException) // Rewritten commits can be gone
				continue;
			foreach (ref PullThread thread; threads)
				if (map.follow(thread.place.path, thread.place.line))
				{
					thread.place.commit = to;
					pulls.moveThread(thread.id, thread.place);
				}
		}
}

/// Threads of a pull request, for its page.
final class Discussion : Margin
{
	/// Threads and events of pull, whose page is at url. Without changes, diff is empty.
	this(ref const Repository repo, ref const Pull pull, string url, PullThread[] threads, PullEvent[] events,
		ref const Diff diff, References references, bool canWrite, Draft draft)
	{
		this.references = references;
		this.repo = repo;
		this.pull = pull;
		this.url = url;
		this.canWrite = canWrite;
		this.draft = draft;
		foreach (ref PullThread thread; threads)
			this.threads[thread.id] = thread;
		foreach (ref PullEvent event; events)
			if (event.thread)
				comments[event.thread] ~= event;
		if (canWrite && draft.spot.isNull == false)
		{
			Nullable!Found found = findLine(diff, pull, draft.spot.get);
			if (found.isNull == false)
				asked = nullable(found.get.place);
		}

		if (threads.length == 0)
			return;
		// Those outdated are at another commit, so no line here has their place
		long[][Place] waiting;
		foreach (ref PullThread thread; threads)
			waiting[thread.place] ~= thread.id;
		foreach (ref const DiffFile file; diff.files)
			foreach (ref const DiffLine line; file.lines)
			{
				Place place;
				if (locate(file, line, pull, place))
					if (long[] *found = place in waiting)
						placed[place] = *found;
			}
	}

	/// True if the draft has a form of its own on the page.
	bool hasDraft()
	{
		return asked.isNull == false || (canWrite && draft.thread in threads);
	}

	/// Write a comment on a line, as something that happened. Its thread comes along if
	/// the changes do not have the line.
	void putEvent(ref Html html, ref const PullEvent event)
	{
		// Deleted while the page was being made
		if (event.thread !in threads)
			return;
		PullThread thread = threads[event.thread];
		string where = text(thread.place.path, ", line ", thread.place.line);
		if (thread.place in placed || comments[event.thread][0].id != event.id)
		{
			html.putf!`<p class="event">%s commented on <a href="#event-%d">%s</a> `(
				authorName(event.author), event.id, where);
			putAge(html, event.created);
			html.put(`</p>`);
			return;
		}
		html.putf!(`<div class="panel"><p class="panel-title remark">%s <span class="label outdated">outdated</span>`~
			`</p><div class="scroll"><table class="code"><tbody>`)(where);
		foreach (ref const DiffLine line; unpackLines(thread.excerpt))
			putDiffLine(html, line, null);
		html.put(`</tbody></table></div>`);
		putThread(html, thread.id);
		html.put(`</div>`);
	}

	bool canAsk() { return canWrite; }

	void putBelow(ref Html html, ref const DiffFile file, ref const DiffLine line)
	{
		Place place;
		if ((placed.length == 0 && asked.isNull) || locate(file, line, pull, place) == false)
			return;
		if (long[] *found = place in placed)
			foreach (long thread; *found)
			{
				html.put(`<tr class="remarks"><td colspan="3">`);
				putThread(html, thread);
				html.put(`</td></tr>`);
			}
		if (asked.isNull || asked.get != place)
			return;
		html.put(`<tr class="remarks"><td colspan="3"><div class="thread" id="draft">`);
		putNotices(html, draft.error, null);
		html.putf!(`<form class="form" method="post" action="%s/comment#draft">`~
			`<input type="hidden" name="on" value="%s"><input type="hidden" name="commit" value="%s">`)(
			url, draft.spot.get.toString(), place.commit.toString());
		putTextField(html, text("Comment on line ", place.line), 4, draft.text);
		html.putf!`<button class="button">Comment</button> <a class="button" href="%s#%s">Cancel</a></form></div>`(
			url, draft.spot.get.file);
		html.put(`</td></tr>`);
	}

private:
	References references;
	Repository repo;
	Pull pull;
	string url;
	bool canWrite;
	Draft draft;
	/// Line that the draft is about.
	Nullable!Place asked;
	PullThread[long] threads;
	/// Comments by thread, oldest first.
	PullEvent[][long] comments;
	/// Threads shown in the changes.
	long[][Place] placed;

	/// Write the comments of a thread, and a form to answer.
	void putThread(ref Html html, long id)
	{
		html.putf!`<div class="thread" id="thread-%d">`(id);
		foreach (ref PullEvent comment; comments.get(id, null))
		{
			html.putf!`<div class="said" id="event-%d"><p><b>%s</b> `(comment.id, authorName(comment.author));
			putAge(html, comment.created);
			html.put(`</p>`);
			putMarkdown(html, references, repo, pull.branch, comment.body);
			html.put(`</div>`);
		}
		if (canWrite)
		{
			bool answered = draft.thread == id;
			html.put(answered ? `<details open>` : `<details>`);
			html.put(`<summary>Reply</summary>`);
			if (answered)
				putNotices(html, draft.error, null);
			html.putf!(`<form class="form" method="post" action="%s/comment#thread-%d">`~
				`<input type="hidden" name="thread" value="%d">`)(url, id, id);
			putTextField(html, "Reply", 4, answered ? draft.text : null);
			html.put(`<button class="button">Reply</button></form></details>`);
		}
		html.put(`</div>`);
	}
}

/// Name to show for whoever wrote something.
string authorName(string name)
{
	return name ? name : "Someone who left";
}

/// Write the field for the text of a comment.
void putTextField(ref Html html, string label, size_t rows, string entered)
{
	// Browsers drop the first line break of a textarea
	html.putf!(`<label>%s<textarea name="body" rows="%d" maxlength="%d">`~"\n"~`%s</textarea></label>`)(
		label, rows, Remark.LENGTH_MAX, entered);
}

/// Write the fields for the title and description of an issue or pull request.
void putTitleFields(ref Html html, string title, string description)
{
	// Browsers drop the first line break of a textarea
	html.putf!(`<label>Title<input name="title" value="%s" maxlength="%d" required></label>`~
		`<label>Description<textarea name="description" rows="8" maxlength="%d">`~"\n"~`%s</textarea></label>`)(
		title, Title.LENGTH_MAX, Remark.LENGTH_MAX, description);
}

/// Write a label for the state of an issue or pull request.
void putState(ref Html html, string state)
{
	html.putf!`<span class="label %s">%s</span>`(state, state);
}

/// Write Markdown whose links are about the revision at, and that can refer to issues and
/// pull requests of repo.
void putMarkdown(ref Html html, References references, ref const Repository repo, string at, string document)
{
	html.put(`<div class="panel-body markdown">`);
	html.put(renderMarkdown(document, (string page, TreePath path) => fileUrl(repo, page, at, path),
		(char sign, long number) => references.find(repo, sign, number)));
	html.put(`</div>`);
}

private:

/// Get the place of a line in the changes of pull. False if it is not from a file.
bool locate(ref const DiffFile file, ref const DiffLine line, ref const Pull pull, out Place place)
{
	final switch (line.kind)
	{
	case DiffLine.Kind.context:
	case DiffLine.Kind.added:
		place = Place(Side.after, pull.head, file.path, line.newLine);
		return true;
	case DiffLine.Kind.deleted:
		place = Place(Side.before, pull.base, file.oldPath, line.oldLine);
		return true;
	case DiffLine.Kind.hunk:
	case DiffLine.Kind.note:
		return false;
	}
}

/// Line at index, and up to three before it.
const(DiffLine)[] excerpt(const(DiffLine)[] lines, size_t index)
{
	size_t start = index;
	while (start > 0 && index - start < 3 && lines[start - 1].kind != DiffLine.Kind.hunk &&
		lines[start - 1].kind != DiffLine.Kind.note)
		start--;
	return lines[start .. index + 1];
}

/// Lines as text for the database, "KIND OLD NEW TEXT" each. Long ones are cut.
string packLines(const(DiffLine)[] lines)
{
	import std.algorithm.comparison : min;
	/// Longest line kept, in bytes.
	enum size_t LENGTH_MAX = 500;
	string packed;
	foreach (ref const DiffLine line; lines)
		packed ~= text(line.kind, " ", line.oldLine, " ", line.newLine, " ",
			toText(line.text[0 .. min($, LENGTH_MAX)]), "\n");
	return packed;
}

/// Lines from what packLines made.
DiffLine[] unpackLines(string packed)
{
	DiffLine[] lines;
	while (packed.length)
	{
		string line = cut(packed, '\n');
		DiffLine.Kind kind = cut(line, ' ').to!(DiffLine.Kind);
		size_t oldLine = cut(line, ' ').to!size_t;
		size_t newLine = cut(line, ' ').to!size_t;
		lines ~= DiffLine(kind, oldLine, newLine, line);
	}
	return lines;
}
unittest
{
	import std.array : replicate;
	DiffLine[] lines = [
		DiffLine(DiffLine.Kind.hunk, 0, 0, "@@"),
		DiffLine(DiffLine.Kind.context, 1, 1, " a  b "),
		DiffLine(DiffLine.Kind.deleted, 2, 0, ""),
		DiffLine(DiffLine.Kind.added, 0, 2, "\tc"),
		DiffLine(DiffLine.Kind.added, 0, 3, "d"),
		DiffLine(DiffLine.Kind.added, 0, 4, "e"),
	];
	assert(excerpt(lines, 1) == lines[1 .. 2] && excerpt(lines, 3) == lines[1 .. 4]);
	assert(excerpt(lines, 5) == lines[2 .. 6]);
	assert(unpackLines(packLines(lines)) == lines);
	assert(unpackLines(packLines([DiffLine(DiffLine.Kind.added, 0, 1, "x".replicate(1000))]))[0].text.length == 500);
}
