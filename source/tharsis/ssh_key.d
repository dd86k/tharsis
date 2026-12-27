/// Public keys to log in with over SSH.
module tharsis.ssh_key;

import std.typecons : Nullable, nullable;

/// Public key that sshd accepts, safe to write in an authorized_keys file.
struct SshKey
{
	/// Longest line accepted, in bytes. RSA keys of 16384 bits have 3 KB.
	enum size_t LENGTH_MAX = 8192;

	/// Like "ssh-ed25519".
	string type;
	/// What the owner calls it, usually "user@computer". Can be empty.
	string comment;
	/// Key as in the wire format of SSH, which includes the type
	private immutable(ubyte)[] blob;

	/// Key from the line of a .pub file, or null if it is something else or too weak.
	static Nullable!SshKey parse(string line)
	{
		import std.ascii : isControl;
		import std.string : strip;
		import std.utf : UTFException, validate;
		import tharsis.git : cut;

		if (line.length > LENGTH_MAX)
			return Nullable!SshKey();
		try
			validate(line);
		catch (UTFException)
			return Nullable!SshKey();
		string rest = line.strip;
		foreach (char c; rest)
			if (isControl(c))
				return Nullable!SshKey();
		string type = cut(rest, ' ');
		Nullable!SshKey key = parseBlob(cut(rest, ' '));
		if (key.isNull || key.get.type != type)
			return Nullable!SshKey();
		key.get.comment = rest.strip;
		return key;
	}

	/// Key without a comment from only its Base64 part, or null like parse.
	static Nullable!SshKey parseBlob(string base64)
	{
		import std.base64 : Base64, Base64Exception;
		immutable(ubyte)[] blob;
		try
			blob = Base64.decode(base64).idup;
		catch (Base64Exception)
			return Nullable!SshKey();
		string type = readType(blob);
		return type ? nullable(SshKey(type, null, blob)) : Nullable!SshKey();
	}

	/// Base64 part, always the same for the same key.
	string base64() const
	{
		import std.base64 : Base64;
		return Base64.encode(blob);
	}

	/// Digest to compare keys by eye, as ssh-keygen -l shows it.
	string fingerprint() const
	{
		import std.base64 : Base64, Base64Impl;
		import std.digest.sha : sha256Of;
		return "SHA256:" ~ Base64Impl!('+', '/', Base64.NoPadding).encode(sha256Of(blob)[]).idup;
	}
}

private:

/// Type of the key in blob, or null if it is malformed, too weak, or not supported.
string readType(immutable(ubyte)[] blob)
{
	/// Smallest RSA modulus, in bytes.
	enum size_t RSA_MIN = 2048 / 8;

	string[] fields;
	while (blob.length)
	{
		if (blob.length < 4)
			return null;
		size_t length = blob[0] << 24 | blob[1] << 16 | blob[2] << 8 | blob[3];
		blob = blob[4 .. $];
		if (length > blob.length)
			return null;
		fields ~= cast(string)blob[0 .. length];
		blob = blob[length .. $];
	}
	if (fields.length == 0)
		return null;

	string type = fields[0];
	bool good;
	switch (type)
	{
	case "ssh-ed25519":
		good = fields.length == 2 && fields[1].length == 32;
		break;
	case "sk-ssh-ed25519@openssh.com":
		good = fields.length == 3 && fields[1].length == 32;
		break;
	case "ecdsa-sha2-nistp256":
	case "ecdsa-sha2-nistp384":
	case "ecdsa-sha2-nistp521":
		good = fields.length == 3 && fields[1] == type["ecdsa-sha2-".length .. $];
		break;
	case "sk-ecdsa-sha2-nistp256@openssh.com":
		good = fields.length == 4 && fields[1] == "nistp256";
		break;
	case "ssh-rsa":
		if (fields.length != 3)
			break;
		string modulus = fields[2];
		while (modulus.length && modulus[0] == 0)
			modulus = modulus[1 .. $];
		good = modulus.length >= RSA_MIN;
		break;
	default:
	}
	return good ? type : null;
}

/// Base64 of fields in the wire format.
version (unittest) string encodeFields(string[] fields...)
{
	import std.base64 : Base64;
	import std.bitmanip : nativeToBigEndian;
	ubyte[] blob;
	foreach (string field; fields)
		blob ~= nativeToBigEndian(cast(uint)field.length)[] ~ cast(const(ubyte)[])field;
	return Base64.encode(blob);
}
unittest
{
	import std.algorithm.searching : startsWith;
	import std.array : replicate;

	enum BLOB = "AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl";
	SshKey key = SshKey.parse("ssh-ed25519 " ~ BLOB ~ " dd at home\r\n").get;
	assert(key.type == "ssh-ed25519" && key.comment == "dd at home" && key.base64 == BLOB);
	assert(key.fingerprint == "SHA256:+DiY3wvvV6TuJJhbpZisF/zLDA0zPMSvHdkr4UvCOqU");
	assert(SshKey.parse("ssh-ed25519 " ~ BLOB).get.comment.length == 0);
	assert(SshKey.parseBlob(BLOB).get.base64 == BLOB);

	string big = "\0" ~ "\xff".replicate(256);
	string curve = "x".replicate(65);
	string edwards = "x".replicate(32);
	foreach (string[] good; [
		["ssh-rsa", "\1\0\1", big],
		["ecdsa-sha2-nistp256", "nistp256", curve],
		["sk-ecdsa-sha2-nistp256@openssh.com", "nistp256", curve, "ssh:"],
		["sk-ssh-ed25519@openssh.com", edwards, "ssh:"],
	])
		assert(SshKey.parse(good[0] ~ " " ~ encodeFields(good)).get.type == good[0], good[0]);
	foreach (string[] bad; [
		["ssh-rsa", "\1\0\1", big[0 .. $ - 1]],
		["ssh-rsa", "\1\0\1", "\0".replicate(300)],
		["ssh-rsa", "\1\0\1"],
		["ssh-dss", "a", "b", "c", "d"],
		["ssh-ed25519", edwards[1 .. $]],
		["ssh-ed25519", edwards, "more"],
		["ecdsa-sha2-nistp256", "nistp384", curve],
		["ssh-ed25519-cert-v01@openssh.com", edwards],
		[""],
	])
		assert(SshKey.parse(bad[0] ~ " " ~ encodeFields(bad)).isNull, bad[0]);
	foreach (string bad; [
		"",
		"ssh-ed25519",
		BLOB,
		"ssh-rsa " ~ BLOB,
		"ssh-ed25519  " ~ BLOB,
		"ssh-ed25519 " ~ BLOB[0 .. $ - 4],
		"ssh-ed25519 " ~ BLOB ~ "AAAA",
		"ssh-ed25519 " ~ BLOB ~ " a\nssh-ed25519 " ~ BLOB,
		"ssh-ed25519 " ~ BLOB ~ " \xff",
		`command="id" ssh-ed25519 ` ~ BLOB,
		"-----BEGIN OPENSSH PRIVATE KEY-----",
		"ssh-ed25519 " ~ BLOB ~ " " ~ "x".replicate(SshKey.LENGTH_MAX),
	])
		assert(SshKey.parse(bad).isNull, bad);
	assert(SshKey.parseBlob("/////w==").isNull && SshKey.parseBlob(null).isNull);
}
