/// Access and description of repositories.
module sections.settings;

import std.array : replicate, split;
import std.format : format;
import harness;

///
void testSettings()
{
	serveForge();
	string local = makeLocal();
	create("alice", "tools");
	create("Bob", "tools", "public=on");
	string repos = url ~ "/repos";
	string tools = repos ~ "/alice/tools";
	string settings = tools ~ "/settings";
	string saved = format("303 %s?saved=1", settings);
	same("as visitor", status(VISITOR, settings), format("303 %s/login?next=/repos/alice/tools/settings", url));
	same("as user", status("Bob", settings), "404");
	same("as owner", status("alice", settings), "200");
	same("as admin", status("root", settings), "200");
	same("public as user", status("alice", repos ~ "/Bob/tools/settings"), "403");
	same("change public as user", status("alice", "-d", "public=on", repos ~ "/Bob/tools/settings"), "403");
	same("from elsewhere", status("alice", "-H", "Origin: http://evil", "-d", "public=on", settings), "403");
	lacks("tab as user", page("alice", repos ~ "/Bob/tools"), "/settings");
	same("add unknown user", status("alice", "-d", "name=nobody&access=read", settings), "400");
	same("add with bad level", status("alice", "-d", "name=carol&access=owner", settings), "400");
	lacks("members before", page("alice", settings), "carol");

	same("add reader", status("alice", "-d", "name=carol&access=read", settings), saved);
	string content = page("alice", settings);
	has("members after", content, "carol");
	lacks("other users", content, "Bob");
	string access = "access-" ~ content.between(`"access-`, `"`)[0];
	same("read as reader", status("carol", tools), "200");
	has("list as reader", page("carol", repos), "alice/tools");
	same("as reader", status("carol", settings), "403");
	refused("push as reader", "not push",
		"git", "-C", local, "push", remote("carol", "alice/tools"), "HEAD:carol");
	same("make writer", status("alice", "-d", access ~ "=write", settings), saved);
	ok("push as writer", "git", "-C", local, "push", "-q", remote("carol", "alice/tools"), "HEAD:carol");
	same("as writer", status("carol", settings), "403");
	same("keep members", status("alice", "-d", "public=on", settings), saved);
	ok("push as kept writer", "git", "-C", local, "push", "-q", remote("carol", "alice/tools"), "HEAD:kept");
	same("now public", status(VISITOR, tools), "200");
	same("remove member", status("alice", "-d", access ~ "=none", settings), saved);
	same("read as removed", status("carol", tools), "404");
	refused("clone as removed", "not found", "git", "clone", remote("carol", "alice/tools"), work ~ "/no");

	string describe = settings ~ "/description";
	same("describe", status("alice", "--data-urlencode", "description= Café <b> ", describe), saved);
	has("described", page("alice", tools), "<dd>Café &lt;b&gt;</dd>");
	has("described in list", page("alice", repos ~ "/alice"), "<td>Café &lt;b&gt;</td>");
	has("described in settings", page("alice", settings), `value="Café &lt;b&gt;"`);
	foreach (string text; ["a%0Ab", "a%00", "%E9", "0".replicate(501)])
		same(format("describe as '%.9s'", text), status("alice", "-d", "description=" ~ text, describe), "400");
	has("keeps description", page("alice", settings), `value="Café &lt;b&gt;"`);
	same("describe as admin", status("root", "-d", "description=", describe), saved);
	lacks("description removed", page("alice", tools), "Description:");
	string files;
	foreach (string name; list(data ~ "/repos/alice/tools").split)
	{
		if (name.length >= 11 && name[0 .. 11] == "description")
			files ~= name;
	}
	same("no files left", files, "description");
}
