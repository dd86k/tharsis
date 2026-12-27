/// Creating repositories.
module sections.create;

import std.algorithm.searching : count;
import std.array : replicate;
import std.file : dirEntries, SpanMode;
import std.format : format;
import harness;

///
void testCreate()
{
	serveForge();
	string form = url ~ "/new";
	string repos = url ~ "/repos";
	same("form as visitor", status(VISITOR, form), format("303 %s/login?next=/new", url));
	same("as visitor", status(VISITOR, "-d", "name=x&branch=main", form), format("303 %s/login?next=/repos", url));
	same("from elsewhere", status("alice", "-H", "Origin: http://evil", "-d", "name=x&branch=main", form), "403");
	foreach (string name; ["", ".git", "../x", "a/b", "a b", "a.", `a\b`, "a\nb"])
		same(format("name '%s'", name),
			status("alice", "--data-urlencode", "name=" ~ name, "-d", "branch=main", form), "400");
	foreach (string branch; ["", "HEAD", "-x", "a..b", "a.lock", "$(id)"])
		same(format("branch '%s'", branch),
			status("alice", "--data-urlencode", "branch=" ~ branch, "-d", "name=x", form), "400");
	foreach (string text; ["a%0Ab", "a%00", "%E9", "0".replicate(501)])
		same(format("described as '%.9s'", text),
			status("Bob", "-d", "name=x&branch=main&description=" ~ text, form), "400");
	string folder = data ~ "/repos";
	check("nothing created", dirEntries(folder, SpanMode.shallow).empty, "there is something");

	same("create", status("alice", "-d", "name=tools&branch=main&description=My+%3Ctools%3E", form),
		format("303 %s/alice/tools", repos));
	same("create again", status("alice", "-d", "name=tools&branch=main", form), "400");
	same("same name as another user", status("Bob", "-d", "name=tools&branch=main&public=on", form),
		format("303 %s/Bob/tools", repos));
	foreach (string user; ["alice", "Bob"])
		same("on disk", list(folder ~ "/" ~ user), "tools");
	string content = page("alice", repos ~ "/alice/tools");
	has("description", content, "My &lt;tools&gt;");
	has("first push", content, format("git remote add origin %s/alice/tools", repos));
	has("owner link", content, `href="/repos/alice"`);
	foreach (string path; ["changelog", "compare", "files", "refs"])
		same(path ~ " while empty", status("alice", repos ~ "/alice/tools/" ~ path), "200");

	Program[] race;
	foreach (size_t i; 0 .. 8)
		race ~= startStatus("alice", "-d", "name=race&branch=main", form);
	string[] answers;
	foreach (Program program; race)
		answers ~= statusOf(finish(program))[0 .. 3];
	same("same name at once", format("%d created, %d refused", answers.count("303"), answers.count("400")),
		"1 created, 7 refused");
}
