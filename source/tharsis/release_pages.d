/// Pages to make releases out of tags, and to upload and download their files.
module tharsis.release_pages;

import std.conv : ConvException, text, to;
import std.path : buildPath;
import std.stdio : File;
import std.typecons : Nullable;
import ddhttpd;
import ddlogger;
import tharsis.accounts : Access, AccountStore;
import tharsis.discussion : authorName;
import tharsis.finder : RepositoryFinder;
import tharsis.form_files : FORM_FILES_MAX, FormFiles, SentFile;
import tharsis.git : Ref, Repository, TreePath;
import tharsis.html : encodeUrl, Html;
import tharsis.limits : VisitorLimits;
import tharsis.locks : Hold, RepositoryLocks, Use;
import tharsis.markdown : renderMarkdown;
import tharsis.parts;
import tharsis.pulls : Remark, Title;
import tharsis.releases;
import tharsis.store : RepositoryStore;
import tharsis.web;

/// Releases on a page. Each has its notes and files.
private enum RELEASES_SIZE = 10;

/// Shown when a title is not acceptable.
private enum TITLE_RULE = text("The title has to be a line of up to ", Title.LENGTH_MAX, " characters.");
/// Shown when the notes are not acceptable.
private enum NOTES_RULE = "The notes are too long.";

/// Serves the releases of repositories.
final class ReleasePages
{
	/// Uploads have up to uploadLimit bytes, and are in store as they arrive.
	this(ReleaseStore releases, AccountStore accounts, RepositoryStore store, RepositoryFinder finder,
		RepositoryLocks locks, VisitorLimits limits, size_t uploadLimit)
	{
		this.releases = releases;
		this.accounts = accounts;
		this.store = store;
		this.finder = finder;
		this.locks = locks;
		this.limits = limits;
		this.uploadLimit = uploadLimit;
	}

	/// Add the release routes to server, besides the one for uploads.
	void addRoutes(HTTPServer server)
	{
		void add(string path, RequestHandler handler)
		{
			RequestHandler limited = limits.limit(handler);
			server.get(path, limited).head(path, limited);
		}
		void form(string path, RequestHandler handler)
		{
			server.post(path, formHandler(handler));
		}
		enum RELEASES = "/repos/:owner/:repo/releases";
		add(RELEASES, &replyList);
		// NOTE: Before the numbers, as the first match counts
		add(RELEASES ~ "/new", &replyNew);
		form(RELEASES ~ "/new", &create);
		add(RELEASES ~ "/:number", &replyRelease);
		form(RELEASES ~ "/:number/edit", &edit);
		form(RELEASES ~ "/:number/delete", &remove);
		form(RELEASES ~ "/:number/delete-file", &removeFile);
		add(RELEASES ~ "/:number/:file", &replyFile);
	}

	/// Keep the files sent to a release as they arrive, then add them to it. For the
	/// ddhttpd requestCheck, once the params of the request are set.
	void receive(ref HTTPRequest req)
	{
		requireSameOrigin(req);
		Repository repo;
		Release release;
		requirePush(req, repo, release);
		if (sentLength(req) > uploadLimit)
			throw new HTTPServerException(HTTPStatus.contentTooLarge,
				text("Only ", formatSize(uploadLimit), " can be uploaded at once"));

		FormFiles files = new FormFiles(req.header("Content-Type"), &store.temporaryPath);
		void finished(ref HTTPRequest whole)
		{
			scope(exit) files.discard();
			addFiles(whole, files.finish());
		}
		req.maxUploadSize(uploadLimit);
		req.streamBody(&files.write, &finished, &files.discard);
	}

private:
	ReleaseStore releases;
	AccountStore accounts;
	RepositoryStore store;
	RepositoryFinder finder;
	RepositoryLocks locks;
	VisitorLimits limits;
	size_t uploadLimit;

	/// Reply with the releases of a repository.
	void replyList(ref HTTPRequest req)
	{
		Viewer viewer = identify(req, accounts);
		Repository repo = finder.find(req, viewer);
		size_t page = pageNumber(req);
		// One more to know if there is a next page
		Release[] found = releases.list(repo.name, RELEASES_SIZE + 1, (page - 1) * RELEASES_SIZE);
		bool more = found.length > RELEASES_SIZE;
		if (more)
			found = found[0 .. RELEASES_SIZE];

		Html html = startPage(viewer, limits, repo, Tab.releases, null);
		html.put(`<div class="panel"><div class="panel-title"><h1>Releases</h1>`);
		if (canPush(viewer, repo))
			html.putf!`<a class="tools button" href="%s">New release</a>`(pageUrl(repo, "releases/new"));
		html.put(`</div>`);
		if (found.length == 0)
			html.put(`<p class="panel-body">None here.</p>`);
		html.put(`</div>`);
		Ref[] refs = found.length ? repo.refs() : null;
		foreach (ref Release release; found)
		{
			putRelease(html, repo, refs, release, "h2");
			html.put(`</div>`);
		}
		html.put(`<p class="pager">`);
		string url = pageUrl(repo, "releases") ~ "?page=";
		if (page > 1)
			html.putf!`<a class="button" href="%s%d">&laquo; Newer</a> `(url, page - 1);
		if (more)
			html.putf!`<a class="button" href="%s%d">Older &raquo;</a>`(url, page + 1);
		html.put(`</p></main>`);
		replyPage(req, viewer, repo.name ~ " releases", html);
	}

	/// Reply with the form for a release, with the "tag" argument chosen.
	void replyNew(ref HTTPRequest req)
	{
		Viewer viewer = requireLogin(req, accounts);
		Repository repo = findPushable(req, viewer);
		putNew(req, viewer, repo, req.query("tag"), null, null, null);
	}

	/// Create a release, or show the form again.
	void create(ref HTTPRequest req)
	{
		import std.string : strip;

		Viewer viewer = requireLogin(req, accounts);
		Repository repo = findPushable(req, viewer);
		Hold hold = locks.take(Use.share, repo.name);
		scope(exit) hold.release();
		// It could be gone after waiting
		repo = findPushable(req, viewer);
		Form form = Form.parse(req.payload);
		string tag = form.get("tag");
		string entered = form.get("title").strip;
		Nullable!Title title = Title.parse(entered.length ? entered : tag);
		Nullable!Remark notes = Remark.parse(form.get("notes"));
		string error;
		long number;
		if (findTag(repo.refs(), tag).isNull)
			error = "Choose a tag that exists.";
		else if (title.isNull)
			error = TITLE_RULE;
		else if (notes.isNull)
			error = NOTES_RULE;
		else
		{
			number = releases.add(repo.name, tag, title.get, notes.get, viewer.account.get.id);
			if (number == 0)
				error = "This tag already has a release.";
		}
		if (error)
		{
			putNew(req, viewer, repo, tag, entered, form.get("notes"), error);
			return;
		}
		logInfo("%s created release %d of %s out of %s", viewer.account.get.name, number, repo.name, tag);
		req.redirect(HTTPStatus.seeOther, releaseUrl(repo, number));
	}

	/// Reply with the form for a release, filled with what was entered.
	void putNew(ref HTTPRequest req, ref const Viewer viewer, ref const Repository repo, string tag, string title,
		string notes, string error)
	{
		long[string] numbers = releases.numbers(repo.name);
		Html html = startPage(viewer, limits, repo, Tab.releases, null);
		html.put(`<div class="panel"><h1 class="panel-title">New release</h1>`);
		putNotices(html, error, null);
		Ref[] tags;
		foreach (ref Ref item; repo.refs())
			if (item.kind == Ref.Kind.tag && item.path !in numbers)
				tags ~= item;
		if (tags.length == 0)
			html.put(`<div class="panel-body"><p>There are no tags without a release. Push one first:</p>`~
				"<pre>git tag -a v1.0\ngit push origin v1.0</pre></div>");
		else
		{
			html.putf!(`<form class="panel-body form" method="post" action="%s">`~
				`<label>Tag <select name="tag" required><option value="">Choose one</option>`)(
				pageUrl(repo, "releases/new"));
			foreach (ref Ref item; tags)
			{
				html.putf!`<option value="%s"`(item.path);
				html.put(item.path == tag ? ` selected>` : `>`);
				html.putf!`%s</option>`(item.path);
			}
			html.put(`</select></label>`);
			putReleaseFields(html, title, notes, "Same as the tag");
			html.put(`<p class="muted">Files can be uploaded once it is created.</p>`~
				`<button class="button">Create release</button></form>`);
		}
		html.put(`</div></main>`);
		replyPage(req, viewer, "New release of " ~ repo.name, html, error ? HTTPStatus.badRequest : HTTPStatus.ok);
	}

	/// Reply with a release.
	void replyRelease(ref HTTPRequest req)
	{
		Viewer viewer = identify(req, accounts);
		Repository repo;
		Release release = findRelease(req, viewer, repo);
		putPage(req, viewer, repo, release, null);
	}

	/// Reply with the page of a release, with an error unless null.
	void putPage(ref HTTPRequest req, ref const Viewer viewer, ref const Repository repo, ref const Release release,
		string error)
	{
		Html html = startPage(viewer, limits, repo, Tab.releases, null);
		putNotices(html, error, null);
		ReleaseFile[] files = putRelease(html, repo, repo.refs(), release, "h1");
		if (canPush(viewer, repo))
		{
			string url = releaseUrl(repo, release.number);
			html.putf!(`<details class="panel-body"><summary>Edit</summary>`~
				`<form class="form" method="post" action="%s/edit">`)(url);
			putReleaseFields(html, release.title, release.notes, null);
			html.putf!(`<button class="button">Save</button></form></details></div>`~
				`<div class="panel"><h2 class="panel-title">Upload</h2>`~
				`<form class="panel-body form" method="post" enctype="multipart/form-data" action="%s/files">`~
				`<label>Files<input type="file" name="files" multiple required></label>`~
				`<p class="muted">Up to %s and %d files at once. Stay on this page until it is done.</p>`~
				`<button class="button">Upload</button></form></div>`)(url, formatSize(uploadLimit), FORM_FILES_MAX);
			html.put(`<div class="panel"><h2 class="panel-title">Delete</h2>`);
			if (files.length)
			{
				html.putf!(`<form class="panel-body form" method="post" action="%s/delete-file">`~
					`<label>File <select name="file" required><option value="">Choose one</option>`)(url);
				foreach (ref ReleaseFile file; files)
					html.putf!`<option value="%s">%s</option>`(file.name, file.name);
				html.put(`</select></label>`~
					`<label class="check"><input type="checkbox" name="confirm" required> Delete this file</label>`~
					`<button class="button">Delete file</button></form>`);
			}
			html.putf!(`<form class="panel-body form" method="post" action="%s/delete">`~
				`<label class="check"><input type="checkbox" name="confirm" required> Delete this release`~
				` and its files</label><p class="muted">The tag stays.</p>`~
				`<button class="button">Delete release</button></form>`)(url);
		}
		html.put(`</div></main>`);
		replyPage(req, viewer, text(repo.name, " ", release.title), html,
			error ? HTTPStatus.badRequest : HTTPStatus.ok);
	}

	/// Write a release and its files, without the end of its panel. The files.
	ReleaseFile[] putRelease(ref Html html, ref const Repository repo, Ref[] refs, ref const Release release,
		string heading)
	{
		string url = releaseUrl(repo, release.number);
		html.putf!(`<div class="panel"><div class="panel-title"><%s><a href="%s">%s</a></%s></div>`~
			`<p class="panel-body bar">`)(heading, url, release.title, heading);
		Nullable!Ref tag = findTag(refs, release.tag);
		if (tag.isNull)
			html.putf!`%s, a tag that is gone. Released by %s, `(release.tag, authorName(release.author));
		else
		{
			putLabel(html, repo, tag.get);
			html.put(` `);
			putHash(html, repo, tag.get.commit);
			html.putf!` released by %s, `(authorName(release.author));
		}
		putAge(html, release.created);
		html.put(`</p>`);
		if (release.notes.length)
		{
			string at = tag.isNull ? "HEAD" : tag.get.name;
			html.put(`<div class="panel-body markdown">`);
			html.put(renderMarkdown(release.notes, (string page, TreePath path) => fileUrl(repo, page, at, path)));
			html.put(`</div>`);
		}
		if (tag.isNull == false)
		{
			html.put(`<p class="panel-body">Source code: `);
			putArchives(html, repo, tag.get.name);
			html.put(`</p>`);
		}
		ReleaseFile[] files = releases.files(release.id);
		if (files.length == 0)
			return files;
		html.put(`<div class="scroll"><table class="list"><thead><tr><th>File</th><th>SHA-256</th>`~
			`<th class="number">Size</th></tr></thead><tbody>`);
		foreach (ref ReleaseFile file; files)
			html.putf!(`<tr><td><a class="repo" href="%s/%s">%s</a></td>`~
				`<td class="digest"><code class="copy">%s</code></td><td class="number">%s</td></tr>`)(
				url, encodeUrl(file.name), file.name, file.sha256, formatSize(file.size));
		html.put(`</tbody></table></div>`);
		return files;
	}

	/// Reply with a file to download.
	void replyFile(ref HTTPRequest req)
	{
		Viewer viewer = identify(req, accounts);
		Repository repo;
		Release release = findRelease(req, viewer, repo);
		Nullable!ReleaseFile file = releases.file(release.id, req.params["file"]);
		if (file.isNull)
			throw new HTTPServerException(HTTPStatus.notFound, "File not found");
		Download download = new Download(buildPath(repo.releaseFiles, file.get.key));
		// NOTE: Files are untrusted, they must never run as a page of this site
		req.addHeader("X-Content-Type-Options", "nosniff")
			.addHeader("Cache-Control", "private, no-cache")
			.addHeader("Content-Security-Policy", "default-src 'none'; sandbox")
			.addHeader("Content-Disposition", "attachment; filename*=UTF-8''" ~ encodeUrl(file.get.name));
		req.replyStream(HTTPStatus.ok, &download.read, ContentType.applicationOctetStream, download.length,
			&download.close);
	}

	/// Add files that arrived to the release named in the URL, or show it again.
	void addFiles(ref HTTPRequest req, SentFile[] sent)
	{
		import std.file : exists, mkdirRecurse, remove, rename;
		import std.uuid : randomUUID;

		Repository repo;
		Release release;
		Hold hold;
		// Everything could be different since the upload started
		Viewer viewer = takeRelease(req, repo, release, hold);
		scope(exit) hold.release();
		if (sent.length == 0)
		{
			putPage(req, viewer, repo, release, "Choose files to upload.");
			return;
		}
		ReleaseFile[] files;
		foreach (ref SentFile file; sent)
		{
			Nullable!FileName name = FileName.parse(file.name);
			if (name.isNull)
			{
				putPage(req, viewer, repo, release, text("The name of ", toText(file.name),
					" cannot be used, so nothing was added. Try letters, digits, and dashes."));
				return;
			}
			files ~= ReleaseFile(name.get.toString(), randomUUID().toString(), file.size, file.sha256);
		}

		string folder = repo.releaseFiles;
		mkdirRecurse(folder);
		bool added;
		scope(exit)
			if (added == false)
				foreach (ref ReleaseFile file; files)
					if (exists(buildPath(folder, file.key)))
						remove(buildPath(folder, file.key));
		foreach (size_t i, ref ReleaseFile file; files)
			rename(sent[i].path, buildPath(folder, file.key));
		string taken = releases.addFiles(release.id, files);
		if (taken)
		{
			putPage(req, viewer, repo, release, text("There already is a file called ", taken,
				", so nothing was added. Delete it first to replace it."));
			return;
		}
		added = true;
		foreach (ref ReleaseFile file; files)
			logInfo("%s added %s, %d bytes, to release %d of %s", viewer.account.get.name, file.name, file.size,
				release.number, repo.name);
		req.redirect(HTTPStatus.seeOther, releaseUrl(repo, release.number));
	}

	/// Change the title and notes of a release, or show it again.
	void edit(ref HTTPRequest req)
	{
		Repository repo;
		Release release;
		Viewer viewer = requirePush(req, repo, release);
		Form form = Form.parse(req.payload);
		Nullable!Title title = Title.parse(form.get("title"));
		Nullable!Remark notes = Remark.parse(form.get("notes"));
		if (title.isNull || notes.isNull)
		{
			putPage(req, viewer, repo, release, title.isNull ? TITLE_RULE : NOTES_RULE);
			return;
		}
		releases.edit(release.id, title.get, notes.get);
		logInfo("%s edited release %d of %s", viewer.account.get.name, release.number, repo.name);
		req.redirect(HTTPStatus.seeOther, releaseUrl(repo, release.number));
	}

	/// Delete a release along with its files, or show it again.
	void remove(ref HTTPRequest req)
	{
		Repository repo;
		Release release;
		Hold hold;
		Viewer viewer = takeRelease(req, repo, release, hold);
		scope(exit) hold.release();
		if (Form.parse(req.payload).ticked("confirm") == false)
		{
			putPage(req, viewer, repo, release, "Tick the box to delete this release.");
			return;
		}
		foreach (ref ReleaseFile file; releases.remove(release.id))
			erase(repo, file);
		logInfo("%s deleted release %d of %s, made out of %s", viewer.account.get.name, release.number, repo.name,
			release.tag);
		req.redirect(HTTPStatus.seeOther, pageUrl(repo, "releases"));
	}

	/// Delete a file of a release, or show it again.
	void removeFile(ref HTTPRequest req)
	{
		Repository repo;
		Release release;
		Hold hold;
		Viewer viewer = takeRelease(req, repo, release, hold);
		scope(exit) hold.release();
		Form form = Form.parse(req.payload);
		Nullable!ReleaseFile file = releases.file(release.id, form.get("file"));
		string error;
		if (file.isNull)
			error = "Choose a file that exists.";
		else if (form.ticked("confirm") == false)
			error = "Tick the box to delete this file.";
		if (error)
		{
			putPage(req, viewer, repo, release, error);
			return;
		}
		if (releases.removeFile(release.id, file.get))
			erase(repo, file.get);
		logInfo("%s deleted %s from release %d of %s", viewer.account.get.name, file.get.name, release.number,
			repo.name);
		req.redirect(HTTPStatus.seeOther, releaseUrl(repo, release.number));
	}

	/// Remove a file that no release has anymore from the disk.
	void erase(ref const Repository repo, ref const ReleaseFile file)
	{
		static import std.file;
		string path = buildPath(repo.releaseFiles, file.key);
		try
			std.file.remove(path);
		// Windows does not remove what someone is downloading
		catch (std.file.FileException ex)
			logWarning("Cannot remove %s: %s", path, ex.msg);
	}

	/// True if viewer can push to repo, and so manage its releases.
	bool canPush(ref const Viewer viewer, ref const Repository repo)
	{
		return accounts.access(viewer.account, repo.name) >= Access.write;
	}

	/// Repository named in the URL, which viewer has to be able to push to.
	Repository findPushable(ref HTTPRequest req, ref const Viewer viewer)
	{
		Repository repo = finder.find(req, viewer);
		if (canPush(viewer, repo) == false)
			throw new HTTPServerException(HTTPStatus.forbidden, "Only for those who can push here");
		return repo;
	}

	/// Release named in the URL, and its repository, checked to be readable by viewer.
	Release findRelease(ref HTTPRequest req, ref const Viewer viewer, out Repository repo)
	{
		repo = finder.find(req, viewer);
		long number;
		try
			number = req.params["number"].to!long;
		catch (ConvException) {}
		Nullable!Release release = releases.find(repo.name, number);
		if (release.isNull)
			throw new HTTPServerException(HTTPStatus.notFound, "Release not found");
		return release.get;
	}

	/// Viewer, who has to be able to push to the repository of the release named in the URL.
	Viewer requirePush(ref HTTPRequest req, out Repository repo, out Release release)
	{
		Viewer viewer = requireLogin(req, accounts);
		findPushable(req, viewer);
		release = findRelease(req, viewer, repo);
		return viewer;
	}

	/// Same as requirePush, sharing the repository until hold is released.
	Viewer takeRelease(ref HTTPRequest req, out Repository repo, out Release release, out Hold hold)
	{
		requirePush(req, repo, release);
		hold = locks.take(Use.share, repo.name);
		scope(failure) hold.release();
		// It could be gone after waiting
		return requirePush(req, repo, release);
	}
}

/// URL of a release.
string releaseUrl(ref const Repository repo, long number)
{
	return pageUrl(repo, text("releases/", number));
}

private:

/// File being downloaded.
final class Download
{
	/// Open the file at path.
	this(string path) { file = File(path, "rb"); }

	/// Size in bytes.
	ulong length() { return file.size; }

	/// Read what comes next, as a ddhttpd StreamReader.
	ptrdiff_t read(ubyte[] buffer) { return file.rawRead(buffer).length; }

	/// Close the file.
	void close() { file.close(); }

private:
	File file;
}

/// Tag at path among refs, or null if there is none.
Nullable!Ref findTag(Ref[] refs, string path)
{
	foreach (ref Ref item; refs)
		if (item.kind == Ref.Kind.tag && item.path == path)
			return Nullable!Ref(item);
	return Nullable!Ref();
}

/// Bytes that a request says it has, or 0 if it does not.
ulong sentLength(ref HTTPRequest req)
{
	try
		return req.header("Content-Length").to!ulong;
	catch (ConvException)
		return 0;
}

/// Write the fields for the title and notes of a release. Without a hint for when it is
/// empty, the title is required.
void putReleaseFields(ref Html html, string title, string notes, string hint)
{
	html.putf!`<label>Title<input name="title" value="%s" maxlength="%d" placeholder="%s"`(
		title, Title.LENGTH_MAX, hint);
	html.put(hint ? `>` : ` required>`);
	// Browsers drop the first line break of a textarea
	html.putf!(`</label><label>Notes<textarea name="notes" rows="8" maxlength="%d">`~"\n"~`%s</textarea></label>`)(
		Remark.LENGTH_MAX, notes);
}
