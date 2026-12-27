/// Pages to log in and manage accounts.
module tharsis.account_pages;

import std.typecons : Nullable;
import ddhttpd;
import ddlogger;
import tharsis.accounts;
import tharsis.html : encodeUrl, Html;
import tharsis.locks : Hold, RepositoryLocks, Use;
import tharsis.password : Password;
import tharsis.store : RepositoryStore;
import tharsis.web;

/// Serves the pages for the accounts of a store.
final class AccountPages
{
	///
	this(AccountStore accounts, RepositoryStore store, RepositoryLocks locks)
	{
		this.accounts = accounts;
		this.store = store;
		this.locks = locks;
	}

	/// Add the account routes to server.
	void addRoutes(HTTPServer server)
	{
		void page(string path, RequestHandler handler)
		{
			server.get(path, handler).head(path, handler);
		}
		void form(string path, RequestHandler handler)
		{
			server.post(path, formHandler(handler));
		}
		page("/login", &replyLogin);
		form("/login", &login);
		form("/logout", &logout);
		page("/account", &replyAccount);
		form("/account", &changePassword);
		page("/users", &replyUsers);
		form("/users", &createUser);
		page("/users/:name", &replyUser);
		form("/users/:name", &updateUser);
		form("/users/:name/password", &resetPassword);
		form("/users/:name/delete", &deleteUser);
	}

private:
	AccountStore accounts;
	RepositoryStore store;
	RepositoryLocks locks;

	/// Reply with the login form.
	void replyLogin(ref HTTPRequest req)
	{
		Viewer viewer = identify(req, accounts);
		string next = localPath(req.query("next"));
		if (viewer.account.isNull)
			putLogin(req, viewer, next, null, null);
		else
			req.redirect(HTTPStatus.seeOther, next);
	}

	/// Log in, or show the form again.
	void login(ref HTTPRequest req)
	{
		Form form = Form.parse(req.payload);
		string next = localPath(form.get("next"));
		string name = form.get("name");
		Nullable!Account account;
		string error = "Wrong name or password.";
		try
			account = accounts.authenticate(name, form.get("password"));
		catch (TooManyAttempts ex)
			error = ex.msg ~ ".";
		if (account.isNull)
		{
			Viewer visitor = Viewer(true);
			putLogin(req, visitor, next, name, error);
			return;
		}
		// Whatever session this browser had is replaced
		endSession(req, accounts);
		startSession(req, accounts, account.get);
		logInfo("%s logged in", account.get.name);
		req.redirect(HTTPStatus.seeOther, next);
	}

	/// Log out.
	void logout(ref HTTPRequest req)
	{
		endSession(req, accounts);
		req.redirect(HTTPStatus.seeOther, "/repos");
	}

	/// Reply with the viewer's own account.
	void replyAccount(ref HTTPRequest req)
	{
		Viewer viewer = requireLogin(req, accounts);
		putAccount(req, viewer, null, req.query("saved") ?
			"Password changed. Other sessions were logged out." : null);
	}

	/// Change the viewer's own password.
	void changePassword(ref HTTPRequest req)
	{
		Viewer viewer = requireLogin(req, accounts);
		Account account = viewer.account.get;
		Form form = Form.parse(req.payload);
		Nullable!Password password = Password.parse(form.get("password"));
		string error;
		if (password.isNull)
			error = PASSWORD_RULE;
		else if (form.get("password") != form.get("again"))
			error = "The new passwords are different.";
		else
		{
			try
				if (accounts.authenticate(account.name, form.get("current")).isNull)
					error = "The current password is wrong.";
			catch (TooManyAttempts ex)
				error = ex.msg ~ ".";
		}
		if (error)
		{
			putAccount(req, viewer, error, null);
			return;
		}
		accounts.setPassword(account.id, password.get);
		startSession(req, accounts, account);
		logInfo("%s changed their password", account.name);
		req.redirect(HTTPStatus.seeOther, "/account?saved=1");
	}

	/// Reply with all accounts.
	void replyUsers(ref HTTPRequest req)
	{
		Viewer viewer = requireAdmin(req, accounts);
		putUsers(req, viewer, null, null);
	}

	/// Create an account.
	void createUser(ref HTTPRequest req)
	{
		Viewer viewer = requireAdmin(req, accounts);
		Form form = Form.parse(req.payload);
		Nullable!AccountName name = AccountName.parse(form.get("name"));
		Nullable!Password password = Password.parse(form.get("password"));
		string error;
		if (name.isNull)
			error = "Names have up to 40 letters, digits, dots, dashes, and underscores, "~
				"starting with a letter or digit.";
		else if (password.isNull)
			error = PASSWORD_RULE;
		else if (accounts.create(name.get, password.get, form.ticked("admin")).isNull)
			error = "This name is taken.";
		if (error)
		{
			putUsers(req, viewer, form.get("name"), error);
			return;
		}
		logInfo("%s created account %s", viewer.account.get.name, name.get.toString());
		req.redirect(HTTPStatus.seeOther, "/users");
	}

	/// Reply with one account to manage.
	void replyUser(ref HTTPRequest req)
	{
		Viewer viewer = requireAdmin(req, accounts);
		putUser(req, viewer, findUser(req), null, req.query("saved") ? "Saved." : null);
	}

	/// Change what an account can do.
	void updateUser(ref HTTPRequest req)
	{
		Viewer viewer = requireAdmin(req, accounts);
		Account user = findOther(req, viewer);
		Form form = Form.parse(req.payload);
		accounts.update(user.id, form.ticked("admin"), form.ticked("active"));
		logInfo("%s set account %s to admin %s, active %s", viewer.account.get.name, user.name,
			form.ticked("admin"), form.ticked("active"));
		req.redirect(HTTPStatus.seeOther, userUrl(user) ~ "?saved=1");
	}

	/// Set the password of an account.
	void resetPassword(ref HTTPRequest req)
	{
		Viewer viewer = requireAdmin(req, accounts);
		Account user = findOther(req, viewer);
		Nullable!Password password = Password.parse(Form.parse(req.payload).get("password"));
		if (password.isNull)
		{
			putUser(req, viewer, user, PASSWORD_RULE, null);
			return;
		}
		accounts.setPassword(user.id, password.get);
		logInfo("%s set the password of %s", viewer.account.get.name, user.name);
		req.redirect(HTTPStatus.seeOther, userUrl(user) ~ "?saved=1");
	}

	/// Delete an account.
	void deleteUser(ref HTTPRequest req)
	{
		Viewer viewer = requireAdmin(req, accounts);
		Account user = findOther(req, viewer);
		if (Form.parse(req.payload).ticked("confirm") == false)
		{
			putUser(req, viewer, user, "Tick the box to delete this account.", null);
			return;
		}
		Hold hold = locks.take(Use.own, user.name ~ "/");
		scope(exit) hold.release();
		// Could be gone after waiting
		user = findOther(req, viewer);
		// The next account of this name would get them
		if (store.ownedBy(user).remove() == false)
		{
			putUser(req, viewer, user, "This user still has repositories. Delete them or move their folder "~
				"away first, or make the account inactive.", null);
			return;
		}
		accounts.remove(user.id);
		logInfo("%s deleted account %s", viewer.account.get.name, user.name);
		req.redirect(HTTPStatus.seeOther, "/users");
	}

	/// Account named in the URL. Throws a 404 if there is none.
	Account findUser(ref HTTPRequest req)
	{
		Nullable!AccountName name = AccountName.parse(req.params["name"]);
		if (name.isNull == false)
		{
			Nullable!Account user = accounts.find(name.get);
			if (user.isNull == false)
				return user.get;
		}
		throw new HTTPServerException(HTTPStatus.notFound, "User not found");
	}

	/// Account named in the URL, unless it is the viewer's own. This way an admin
	/// always remains.
	Account findOther(ref HTTPRequest req, ref const Viewer viewer)
	{
		Account user = findUser(req);
		if (user.id == viewer.account.get.id)
			throw new HTTPServerException(HTTPStatus.badRequest, "Cannot do this to your own account");
		return user;
	}

	/// Reply with the login form, filled with what was entered.
	void putLogin(ref HTTPRequest req, ref const Viewer viewer, string next, string name, string error)
	{
		Html html;
		html.put(`<main class="narrow"><div class="panel"><h1 class="panel-title">Log in</h1>`);
		putNotices(html, error, null);
		html.putf!(`<form class="panel-body form" method="post" action="/login">`~
			`<input type="hidden" name="next" value="%s">`~
			`<label>Name<input name="name" value="%s" autocomplete="username" autocapitalize="none"`~
			` required autofocus></label>`~
			`<label>Password<input type="password" name="password" autocomplete="current-password" required></label>`~
			`<button class="button">Log in</button></form></div></main>`)(next, name);
		replyPage(req, viewer, "Log in", html, error ? HTTPStatus.forbidden : HTTPStatus.ok);
	}

	/// Reply with the viewer's account and a form to change its password.
	void putAccount(ref HTTPRequest req, ref const Viewer viewer, string error, string message)
	{
		Html html;
		html.putf!(`<main class="narrow"><div class="panel"><h1 class="panel-title">%s</h1>`~
			`<dl class="panel-body facts"><dt>Role:</dt><dd>%s</dd><dt>Member since:</dt><dd>%s</dd>`~
			`<dt>Repositories:</dt><dd><a href="/repos/%s">Yours</a></dd></dl></div>`~
			`<div class="panel"><h2 class="panel-title">Change password</h2>`)(viewer.account.get.name,
			roleName(viewer.account.get), dateText(viewer.account.get), viewer.account.get.name);
		putNotices(html, error, message);
		html.putf!(`<form class="panel-body form" method="post" action="/account">`~
			`<input type="hidden" name="username" value="%s" autocomplete="username">`~
			`<label>Current password`~
			`<input type="password" name="current" autocomplete="current-password" required></label>`)(
			viewer.account.get.name);
		putNewPassword(html);
		html.put(`<label>New password again`~
			`<input type="password" name="again" autocomplete="new-password" required></label>`~
			`<button class="button">Change password</button></form></div></main>`);
		replyPage(req, viewer, "Account", html, error ? HTTPStatus.badRequest : HTTPStatus.ok);
	}

	/// Reply with all accounts and a form to create one.
	void putUsers(ref HTTPRequest req, ref const Viewer viewer, string name, string error)
	{
		Html html;
		html.put(`<main class="wide"><div class="panel"><h1 class="panel-title">Users</h1>`~
			`<div class="scroll">`~
			`<table class="list"><thead><tr><th>Name</th><th>Role</th>`~
			`<th>Status</th><th>Created</th></tr></thead><tbody>`);
		foreach (ref Account user; accounts.list())
			html.putf!(`<tr><td><a class="repo" href="%s">%s</a></td><td>%s</td>`~
				`<td>%s</td><td class="nowrap">%s</td></tr>`)(
				userUrl(user), user.name, roleName(user), user.active ? "Active" : "Disabled", dateText(user));
		html.put(`</tbody></table></div></div><div class="panel"><h2 class="panel-title">New user</h2>`);
		putNotices(html, error, null);
		html.putf!(`<form class="panel-body form" method="post" action="/users">`~
			`<label>Name<input name="name" value="%s" maxlength="40" autocomplete="off"`~
			` autocapitalize="none" required></label>`)(name);
		putNewPassword(html);
		html.put(`<label class="check"><input type="checkbox" name="admin"> Admin</label>`~
			`<button class="button">Create user</button></form></div></main>`);
		replyPage(req, viewer, "Users", html, error ? HTTPStatus.badRequest : HTTPStatus.ok);
	}

	/// Reply with the forms to manage an account.
	void putUser(ref HTTPRequest req, ref const Viewer viewer, Account user, string error, string message)
	{
		Html html;
		html.putf!`<main class="narrow"><div class="panel"><h1 class="panel-title">%s</h1>`(user.name);
		putNotices(html, error, message);
		if (user.id == viewer.account.get.id)
		{
			html.put(`<p class="panel-body">This is you. Change your password in `~
				`<a href="/account">your account</a>, the rest is up to another admin.</p></div></main>`);
			replyPage(req, viewer, user.name, html);
			return;
		}
		string url = userUrl(user);
		html.putf!`<form class="panel-body form" method="post" action="%s">`(url);
		html.put(user.admin ? `<label class="check"><input type="checkbox" name="admin" checked> ` :
			`<label class="check"><input type="checkbox" name="admin"> `);
		html.put(`Admin, can manage users and all repositories</label>`);
		html.put(user.active ? `<label class="check"><input type="checkbox" name="active" checked> ` :
			`<label class="check"><input type="checkbox" name="active"> `);
		html.put(`Active, can log in</label><button class="button">Save</button></form></div>`);
		html.putf!(`<div class="panel"><h2 class="panel-title">Set password</h2>`~
			`<form class="panel-body form" method="post" action="%s/password">`)(url);
		putNewPassword(html);
		html.putf!(`<button class="button">Set password</button></form></div>`~
			`<div class="panel"><h2 class="panel-title">Delete</h2>`~
			`<form class="panel-body form" method="post" action="%s/delete">`~
			`<label class="check"><input type="checkbox" name="confirm" required> Delete this account for good</label>`~
			`<button class="button">Delete user</button></form></div></main>`)(url);
		replyPage(req, viewer, user.name, html, error ? HTTPStatus.badRequest : HTTPStatus.ok);
	}
}

private:

/// Shown when a password is not acceptable.
enum PASSWORD_RULE = "Passwords need at least 8 characters.";
static assert(Password.LENGTH_MIN == 8);

/// URL to manage an account.
string userUrl(ref const Account user)
{
	return "/users/" ~ encodeUrl(user.name);
}

/// Role of an account, for display.
string roleName(ref const Account user)
{
	return user.admin ? "Admin" : "User";
}

/// Day an account was created.
string dateText(ref const Account user)
{
	import std.datetime.date : Date;
	return (cast(Date)user.created).toISOExtString();
}

/// Write the field for a new password.
void putNewPassword(ref Html html)
{
	html.putf!(`<label>New password<input type="password" name="password" minlength="%d" `~
		`autocomplete="new-password" required></label>`)(Password.LENGTH_MIN);
}
