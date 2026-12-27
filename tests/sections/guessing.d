/// Guessing passwords.
module sections.guessing;

import std.array : replicate;
import harness;

///
void testGuessing()
{
	serveForge();
	create("Bob", "work", "public=on");
	string guesses;
	foreach (size_t i; 0 .. 10)
		guesses ~= login("carol", "password2", "second") ~ " ";
	same("guesses", guesses, "403 ".replicate(10));
	has("too many guesses", page(VISITOR, "-d", "name=carol&password=password1", url ~ "/login"),
		"Too many login attempts");
	same("too many guesses by git", status(VISITOR, "-u", "carol:password1",
		url ~ "/repos/Bob/work/info/refs?service=git-upload-pack"), "429");
	same("others can log in", login("Bob", "password1", "second"), "303");
	same("session of the guessed account", status("carol", url ~ "/account"), "200");
	status("root", "-d", "password=password3", url ~ "/users/carol/password");
	same("reset ends waiting", login("carol", "password3"), "303");
}
