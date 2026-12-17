//! A deliberately small shell grammar, not a prefix allowlist. Recognized reads
//! run as fixed executables with literal argv; the original shell is never run.
//! A supported sort pipeline is assembled from validated argv in a clean Bash
//! process with pipefail, never from the caller's shell text.
use std::path::{Path, PathBuf};

/// Read-only git queries run as fixed subcommands with a flag whitelist. The
/// push/clone/branch-write surface never passes this parser.
fn git_read_only(root: &Path, cwd: &Path, mut args: &[&str]) -> Option<Inspection> {
    let mut cwd = cwd.to_path_buf();
    while args.first() == Some(&"-C") {
        let path = args.get(1)?;
        if path.is_empty() || path.starts_with('-') { return None; }
        cwd = cwd.join(path).canonicalize().ok()?;
        if !cwd.starts_with(root) || !cwd.is_dir() { return None; }
        args = &args[2..];
    }
    const SUBS: &[&str] = &["status", "diff", "log", "show"];
    let sub = args.first()?;
    if !SUBS.contains(&&**sub) {
        return None;
    }
    const FLAGS: &[&str] = &[
        "--short",
        "--branch",
        "--porcelain",
        "--stat",
        "--cached",
        "--staged",
        "--name-only",
        "--name-status",
        "--numstat",
        "--summary",
        "--shortstat",
        "--oneline",
        "--graph",
        "--all",
        "-s",
        "-b",
        "-sb",
    ];
    let mut parsed = vec!["--no-pager".to_owned(), "--no-optional-locks".to_owned()];
    // Repository configuration must not turn an automatically allowed read into
    // execution of fsmonitor, external diff/textconv, or signature helpers.
    for config in ["core.fsmonitor=false", "core.hooksPath=/dev/null", "log.showSignature=false"] {
        parsed.extend(["-c".into(), config.into()]);
    }
    parsed.push((*sub).to_owned());
    if matches!(*sub, "diff" | "show" | "log") {
        parsed.extend(["--no-ext-diff".into(), "--no-textconv".into()]);
    }
    for arg in &args[1..] {
        if arg.starts_with('-') {
            // -U<n> and -n<count> forms, plus the flag whitelist; anything else
            // (formats, output redirections, arbitrary paths outside git's read
            // surface) falls back to the ordinary review path.
            let numeric = arg.strip_prefix("-U").is_some_and(|s| s.parse::<u32>().is_ok())
                || arg.strip_prefix('-').is_some_and(|s| !s.is_empty() && s.parse::<u64>().is_ok());
            let short = arg.len() <= 3 && arg.bytes().skip(1).all(|c| c == b's' || c == b'b');
            if !FLAGS.contains(&&**arg) && !numeric && !short {
                return None;
            }
            parsed.push((*arg).to_owned());
        } else {
            // Words are revisions or repository-relative paths; output stays on
            // stdout, so repository-scoped reads stay read-only.
            parsed.push((*arg).to_owned());
        }
    }
    Some(Inspection {
        cwd,
        program: "/usr/bin/git",
        args: parsed,
        output_filter: None,
        then: vec![],
    })
}

#[derive(PartialEq, Eq)]
pub struct Inspection {
    pub cwd: PathBuf,
    pub program: &'static str,
    pub args: Vec<String>,
    pub output_filter: Option<(bool, usize)>, // tail, number of lines; implemented without a shell
    pub then: Vec<Inspection>, // validated && sequence; never passed to a shell
}
#[derive(Clone, Debug, PartialEq)]
enum Token {
    Word(String),
    And,
    Pipe,
}

fn lex(command: &str) -> Option<Vec<Token>> {
    let mut tokens = vec![];
    let mut word = String::new();
    let mut started = false;
    let mut quote = None;
    let mut chars = command.chars().peekable();
    while let Some(c) = chars.next() {
        // No substitutions, escaping, newlines or control characters, even in
        // quotes. Unsupported syntax stays on the ordinary approval path.
        if c.is_control() && c != '\t' || matches!(c, '$' | '`') || (c == '\\' && quote != Some('\'')) {
            return None;
        }
        if let Some(q) = quote {
            if c == q {
                quote = None;
            } else {
                word.push(c);
            }
        } else {
            match c {
                '\'' | '"' => {
                    quote = Some(c);
                    started = true;
                }
                ' ' | '\t' | '&' => {
                    if started {
                        tokens.push(Token::Word(std::mem::take(&mut word)));
                        started = false;
                    }
                    if c == '&' {
                        if chars.next() != Some('&') {
                            return None;
                        }
                        tokens.push(Token::And);
                    }
                }
                '|' => {
                    if chars.peek()==Some(&'|') { return None; }
                    if started { tokens.push(Token::Word(std::mem::take(&mut word))); started=false; }
                    tokens.push(Token::Pipe);
                }
                ';' | '<' | '>' | '(' | ')' | '{' | '}' | '*' | '?' | '[' | ']' | '~'
                | '#' | '!' => return None,
                _ => {
                    started = true;
                    word.push(c);
                }
            }
        }
    }
    if quote.is_some() {
        return None;
    }
    if started {
        tokens.push(Token::Word(word));
    }
    Some(tokens)
}

fn word(token: &Token) -> Option<&str> {
    match token {
        Token::Word(s) => Some(s),
        Token::And | Token::Pipe => None,
    }
}

fn positive(s: &str) -> bool {
    !s.is_empty()
        && s.bytes().all(|c| c.is_ascii_digit())
        && s.parse::<usize>().is_ok_and(|n| n > 0)
}

fn print_range(s: &str) -> bool {
    let Some(range) = s.strip_suffix('p') else {
        return false;
    };
    match range.split_once(',') {
        Some((a, b)) => positive(a) && positive(b),
        None => positive(range),
    }
}

/// Metadata-only find primaries. In particular, no action can execute a program,
/// write a file, follow links or introduce another filesystem input.
fn find_read_only(root: &Path, cwd: &Path, args: &[&str]) -> Option<Inspection> {
    if args.len()>128 || args.iter().map(|s|s.len()).sum::<usize>()>16*1024 { return None; }
    let split=args.iter().position(|s|s.starts_with('-') || matches!(*s,"!"|"("|")")).unwrap_or(args.len());
    if split==0 || split>8 { return None; }
    for requested in &args[..split] {
        if requested.is_empty() { return None; }
        let lexical=cwd.join(requested);
        // Preserve the user's display prefix, but only for paths without alias
        // components. Reparse immediately before dispatch also rejects swaps.
        if lexical.components().any(|c|matches!(c,std::path::Component::ParentDir)) { return None; }
        let lexical=lexical.components().collect::<PathBuf>();
        let canonical=lexical.canonicalize().ok()?;
        if !canonical.starts_with(root) || canonical!=lexical { return None; }
    }
    let mut index=split;
    let (mut depth,mut operand)=(0usize,true);
    while index<args.len() {
        match args[index] {
            "(" => { depth+=1;if depth>16 { return None; } operand=true;index+=1; }
            ")" => { if depth==0 || operand { return None; } depth-=1;operand=false;index+=1; }
            "-not"|"!" => { operand=true;index+=1; }
            "-a"|"-and"|"-o"|"-or" => { if operand { return None; } operand=true;index+=1; }
            "-print"|"-prune" => { operand=false;index+=1; }
            "-type"|"-name"|"-iname"|"-path"|"-ipath"|"-maxdepth"|"-mindepth" => {
                let flag=args[index];let value=*args.get(index+1)?;
                match flag {
                    "-type" if !matches!(value,"f"|"d"|"l") => return None,
                    "-maxdepth"|"-mindepth" if value.is_empty() || !value.bytes().all(|b|b.is_ascii_digit())
                        || !value.parse::<usize>().is_ok_and(|n|n<=64) => return None,
                    _ if value.len()>1024 => return None,
                    _ => {}
                }
                operand=false;index+=2;
            }
            _ => return None,
        }
    }
    if depth!=0 || index>split && operand { return None; }
    Some(Inspection {cwd:cwd.to_owned(),program:"/usr/bin/find",args:args.iter().map(|s|(*s).to_owned()).collect(),output_filter:None,then:vec![]})
}

fn shell_literal(value: &str) -> String {
    format!("'{}'",value.replace('\'',"'\\''"))
}

pub fn parse(root: &Path, command: &str) -> Option<Inspection> {
    let tokens = lex(command)?;
    let root = root.canonicalize().ok()?;
    let mut cwd = root.clone();
    let mut commands = vec![];
    for group in tokens.split(|t| *t == Token::And) {
        if group.is_empty() { return None; }
        if group.first().and_then(word) == Some("cd") {
            let words = group.iter().map(word).collect::<Option<Vec<_>>>()?;
            let path = match words.as_slice() { ["cd", path] | ["cd", "--", path] => path, _ => return None };
            if path.is_empty() || path.starts_with('-') { return None; }
            cwd = cwd.join(path).canonicalize().ok()?;
            if !cwd.starts_with(&root) || !cwd.is_dir() { return None; }
            continue;
        }
        let mut scoped = vec![Token::Word("cd".into()), Token::Word(cwd.to_str()?.into()), Token::And];
        scoped.extend_from_slice(group);
        commands.push(parse_one(&root, &scoped)?);
        if commands.len() > 8 { return None; }
    }
    if commands.is_empty() { return None; }
    let mut first = commands.remove(0);
    first.then = commands;
    Some(first)
}

fn parse_one(root: &Path, tokens: &[Token]) -> Option<Inspection> {
    if let Some(pipe) = tokens.iter().position(|t|*t==Token::Pipe) {
        let right=tokens[pipe+1..].iter().map(word).collect::<Option<Vec<_>>>()?;
        if matches!(right.as_slice(),["sort"]|["/usr/bin/sort"]) {
            let mut parsed=parse_tokens(root,&tokens[..pipe])?;
            // No new dependency: hosts without these fixed programs retain the
            // ordinary approval/execution path for the original command.
            if parsed.program!="/usr/bin/find" || !Path::new("/bin/bash").is_file()
                || !Path::new("/usr/bin/sort").is_file() { return None; }
            let producer=std::iter::once(parsed.program).chain(parsed.args.iter().map(String::as_str))
                .map(shell_literal).collect::<Vec<_>>().join(" ");
            parsed.program="/bin/bash";
            parsed.args=vec!["--noprofile".into(),"--norc".into(),"-o".into(),"pipefail".into(),"-c".into(),format!("{producer} | /usr/bin/sort")];
            return Some(parsed);
        }
        let tail=match *right.first()? {"head"|"/usr/bin/head"=>false,"tail"|"/usr/bin/tail"=>true,_=>return None};
        let count=match right.as_slice() {[_]=>10,[_,"-n",n] if positive(n)=>n.parse().ok()?,[_,n] if n.starts_with('-') && positive(&n[1..])=>n[1..].parse().ok()?,_=>return None};
        if count>1000 { return None; }
        let mut parsed=parse_tokens(root,&tokens[..pipe])?;
        parsed.output_filter=Some((tail,count));
        return Some(parsed);
    }
    parse_tokens(root,&tokens)
}

fn parse_tokens(root: &Path, tokens: &[Token]) -> Option<Inspection> {
    let mut rest = tokens;
    let root = root.canonicalize().ok()?;
    let mut cwd = root.clone();
    if rest.first().and_then(word) == Some("cd") {
        rest = &rest[1..];
        if rest.first().and_then(word) == Some("--") {
            rest = &rest[1..];
        }
        let path = word(rest.first()?)?;
        if path.is_empty() || path.starts_with('-') || rest.get(1) != Some(&Token::And) {
            return None;
        }
        cwd = crate::tools::resolve(&root, path, false).ok()?;
        if !cwd.is_dir() {
            return None;
        }
        rest = &rest[2..];
    }
    let words = rest.iter().map(word).collect::<Option<Vec<_>>>()?;
    let (name, mut args) = words.split_first()?;
    if *name == "git" || *name == "/usr/bin/git" {
        return git_read_only(&root, &cwd, args);
    }
    if *name=="find" || *name=="/usr/bin/find" {
        return find_read_only(&root,&cwd,args);
    }
    let program = match *name {
        "cat" | "/bin/cat" => "/bin/cat",
        "ls" | "/bin/ls" => "/bin/ls",
        "pwd" | "/bin/pwd" => "/bin/pwd",
        "head" | "/usr/bin/head" => "/usr/bin/head",
        "tail" | "/usr/bin/tail" => "/usr/bin/tail",
        "wc" | "/usr/bin/wc" => "/usr/bin/wc",
        "sed" | "/usr/bin/sed" => "/usr/bin/sed",
        "grep" | "/usr/bin/grep" => "/usr/bin/grep",
        _ => return None,
    };
    let base = program.rsplit('/').next()?;
    let mut parsed = vec![];
    match base {
        "grep" => {
            // Short combined flags from a fixed read-only set. Long options and
            // flag values (which take an argument) fall back to review.
            let allowed = "rlniqvcEF";
            while let Some(arg) = args.first() {
                if *arg == "--" || !arg.starts_with('-') {
                    break;
                }
                if arg.len() < 2 || !arg[1..].chars().all(|c| allowed.contains(c)) {
                    return None;
                }
                parsed.push((*arg).to_owned());
                args = &args[1..];
            }
            if args.len() < 2 {
                // A pattern only, or no pattern: stdin forms stay on review.
                return None;
            }
            parsed.push(args[0].to_owned());
            args = &args[1..];
        }
        "pwd" => {
            if !args.is_empty() {
                return None;
            }
        }
        "sed" => {
            if args.len() < 3 || args[0] != "-n" || !print_range(args[1]) {
                return None;
            }
            parsed.extend(args[..2].iter().map(|s| (*s).to_owned()));
            args = &args[2..];
        }
        "head" | "tail" => {
            if args.first() == Some(&"-n") {
                if !positive(args.get(1)?) {
                    return None;
                }
                parsed.extend(args[..2].iter().map(|s| (*s).to_owned()));
                args = &args[2..];
            } else if let Some(count) = args.first().and_then(|s| s.strip_prefix('-'))
                && positive(count)
            {
                parsed.push(args[0].to_owned());
                args = &args[1..];
            }
        }
        "cat" | "ls" | "wc" => {
            let allowed = match base {
                "cat" => "nbs",
                "ls" => "laAdhtrS1",
                _ => "lwcm",
            };
            while let Some(arg) = args.first() {
                if *arg == "--" || !arg.starts_with('-') {
                    break;
                }
                if arg.len() < 2 || !arg[1..].chars().all(|c| allowed.contains(c)) {
                    return None;
                }
                parsed.push((*arg).to_owned());
                args = &args[1..];
            }
        }
        _ => unreachable!(),
    }
    if args.first() == Some(&"--") {
        args = &args[1..];
    }
    if args.is_empty() && !matches!(base, "ls" | "pwd") {
        return None;
    }
    for path in args {
        if path.is_empty() || path.starts_with('-') {
            return None;
        }
        let path = cwd.join(path).canonicalize().ok()?;
        if !path.starts_with(&root) {
            return None;
        }
        let meta = std::fs::metadata(&path).ok()?;
        if !(meta.is_file() || (base == "ls" || base == "grep") && meta.is_dir()) {
            return None;
        }
        parsed.push(path.to_str()?.to_owned());
    }
    Some(Inspection {
        cwd,
        program,
        args: parsed,
        output_filter: None,
        then: vec![],
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn find_metadata_queries_validate_all_paths_predicates_and_filters() {
        let temp=tempfile::tempdir().unwrap();let root=temp.path();
        std::fs::create_dir(root.join("src")).unwrap();
        std::fs::write(root.join("src/file.rs"),"unchanged").unwrap();
        for command in [
            "find .", "find . -type f -not -path './.git/*' | head -100",
            "find src -maxdepth 2 -mindepth 0 -name '*.rs'",
            "find . '(' -name '*.rs' -o -iname '*.md' ')' -a -type f",
            "find . -path './.git' -prune -o -type f -print",
            "cd src && find . -type f | sort", "find src -type f | /usr/bin/sort",
        ] { assert!(parse(root,command).is_some(),"{command}"); }
        let sorted=parse(root,"find . -type f -not -path './.git/*' | sort").unwrap();
        assert_eq!(sorted.program,"/bin/bash");
        assert_eq!(&sorted.args[..5], &["--noprofile","--norc","-o","pipefail","-c"]);
        assert_eq!(sorted.args[5],"'/usr/bin/find' '.' '-type' 'f' '-not' '-path' './.git/*' | /usr/bin/sort");
        for command in [
            "find .. -name '*.rs'", "find / -type f", "find src/../src -type f",
            "find . -exec touch changed ';'", "find . -execdir sh ';'", "find . -ok cat '{}' ';'",
            "find . -delete", "find . -fprint out", "find . -fprintf out '%p'",
            "find -L . -type f", "find . -follow", "find . -newer /etc/passwd",
            "find . -maxdepth 65", "find . -maxdepth -1", "find . -type f -o",
            "find . '(' -type f", "find . -not", "find . -type z",
            "find . | sort -o out", "find . | sort | sh", "find . | sh",
            "find . -name '$(touch out)'", "find . -type f && touch out",
            "find . | sort; touch out", "cat src/file.rs | sort",
        ] { assert!(parse(root,command).is_none(),"{command}"); }
        let outside=tempfile::tempdir().unwrap();
        std::os::unix::fs::symlink(outside.path(),root.join("escape")).unwrap();
        std::os::unix::fs::symlink(root.join("src"),root.join("alias")).unwrap();
        assert!(parse(root,"find escape -type f").is_none());
        assert!(parse(root,"find alias -type f").is_none());
    }

    #[test]
    fn sort_pipeline_quotes_literal_argv_and_revalidates_starting_paths() {
        let temp=tempfile::tempdir().unwrap();let root=temp.path();
        let name="odd'; touch injected; '";
        std::fs::create_dir(root.join(name)).unwrap();
        let command=format!("find \"{name}\" -type f | sort");
        let parsed=parse(root,&command).unwrap();
        assert!(parsed.args[5].contains("'odd'\\''; touch injected; '\\'''"));
        std::fs::remove_dir(root.join(name)).unwrap();
        std::os::unix::fs::symlink("/",root.join(name)).unwrap();
        assert!(parse(root,&command).is_none());
    }

    #[test]
    fn git_c_and_read_sequences_are_scoped_and_all_or_nothing() {
        let temp = tempfile::tempdir().unwrap(); let root=temp.path();
        std::fs::create_dir(root.join("repo")).unwrap();std::fs::write(root.join("repo/a"), "file").unwrap();
        let parsed = parse(root, "git -C repo status --short --branch && git -C repo log --oneline -5 && cat repo/a | head -2").unwrap();
        assert_eq!(parsed.then.len(), 2);
        assert_eq!(parsed.cwd, root.join("repo").canonicalize().unwrap());
        assert_eq!(parsed.then[1].output_filter, Some((false,2)));
        assert!(parse(root, "cd repo && cat a && pwd").is_some());
        for command in ["git -C / status", "git -C .. log", "git -C repo pull", "git -C repo status && git push", "cat repo/a && touch out", "cat repo/a &&", "cd repo && cd / && pwd"] {
            assert!(parse(root, command).is_none(), "{command}");
        }
    }
    #[test]
    fn bounded_output_pipes_never_admit_a_shell_or_second_file_read() {
        let temp=tempfile::tempdir().unwrap(); let root=temp.path();
        std::fs::write(root.join("view.js"),"function draw() {}\n").unwrap();
        let parsed=parse(root,"grep -n 'function\\|cache' view.js | head -60").unwrap();
        assert_eq!(parsed.program,"/usr/bin/grep"); assert_eq!(parsed.output_filter,Some((false,60)));
        assert_eq!(parse(root,"cat view.js | tail -n 2").unwrap().output_filter,Some((true,2)));
        for command in ["cat view.js | sh","cat view.js | head /etc/passwd","cat view.js | head -1 | sh","cat view.js | head -1; touch out","cat view.js | head -1001","cat view.js || head","cat view.js | head $(touch out)"] {
            assert!(parse(root,command).is_none(),"{command}");
        }
    }

    #[test]
    fn recognizes_read_only_grep_and_git_queries() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path();
        std::fs::write(root.join("game.js"), "Game()\n").unwrap();
        std::fs::create_dir(root.join("sub")).unwrap();
        std::fs::write(root.join("sub/inner.js"), "Game(2)\n").unwrap();
        for command in [
            "grep -n Game game.js",
            "grep -rn Game .",
            "grep -E Game sub",
            "grep Game sub",
            "git status",
            "git status -sb",
            "git diff --stat",
            "git diff -U5 game.js",
            "git log --oneline",
            "git log -3 --oneline",
            "git show abc123",
        ] {
            assert!(parse(root, command).is_some(), "{command}");
        }
        let parsed = parse(root, "git status -sb").unwrap();
        assert_eq!(
            parsed.args[..2],
            ["--no-pager".to_owned(), "--no-optional-locks".to_owned()]
        );
        for command in [
            "grep -e Game game.js",
            "grep -r --include=*.js Game game.js",
            "grep Game",
            "grep Game /etc/passwd",
            "git push origin main",
            "git commit -m x",
            "git clean -df",
            "git log --format=%s",
            "git show --format='%cd'",
            "git diff --output=x",
            "git branch -D x",
            "git fetch origin",
        ] {
            assert!(parse(root, command).is_none(), "{command}");
        }
    }

    #[test]
    fn recognizes_literal_workspace_reads_and_cd() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path();
        std::fs::create_dir(root.join("my app")).unwrap();
        std::fs::write(root.join("my app/Package.swift"), "content").unwrap();
        for command in [
            "cd 'my app' && sed -n '1,200p' Package.swift",
            "cat 'my app/Package.swift'",
            "head -60 'my app/Package.swift'",
            "tail -n 20 'my app/Package.swift'",
            "wc -l 'my app/Package.swift'",
            "ls -la 'my app'",
            "cd -- 'my app' && pwd",
        ] {
            assert!(parse(root, command).is_some(), "{command}");
        }
        let command = format!(
            "cd '{}' && sed -n '1,200p' 'my app/Package.swift'",
            root.display()
        );
        let parsed = parse(root, &command).unwrap();
        assert_eq!(parsed.program, "/usr/bin/sed");
        assert_eq!(parsed.args[1], "1,200p");
        assert!(Path::new(&parsed.args[2]).is_absolute());
    }

    #[test]
    fn rejects_shell_effects_unsafe_options_and_path_escape() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path();
        std::fs::write(root.join("file"), "content").unwrap();
        std::os::unix::fs::symlink("/etc/passwd", root.join("escape")).unwrap();
        for command in [
            "cat file > out",
            "cat file; touch out",
            "cat file && touch out",
            "cat file | sh",
            "cat $(touch out)",
            "cat `touch out`",
            "cat $SECRET",
            "cat file\ntouch out",
            "cat file &",
            "cat f*",
            "cat <(pwd)",
            "sed -i '' '1p' file",
            "sed -n '1w out' file",
            "sed -n '1e touch out' file",
            "sed -n '1p;w out' file",
            "sed -f file file",
            "sed -n -e 1p file",
            "tail -f file",
            "ls -R .",
            "wc --files0-from=file",
            "cat /etc/passwd",
            "cat escape",
            "cd / && cat etc/passwd",
            "cd .. && ls",
            "cd - && pwd",
            "./cat file",
            "env cat file",
            "cat",
            "cat -- -",
            "cat 'file",
            "cat file # ignored",
            "sed -n '1,2p' file --version",
        ] {
            assert!(parse(root, command).is_none(), "{command}");
        }
    }
}
