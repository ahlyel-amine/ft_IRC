# ft_irc: architecture and internals

This document explains how `ircserv` turns bytes from TCP sockets into IRC replies: the data structures, the main loop, how each command is handled, which replies it sends, and where it falls short. It is written for anyone who wants to read, change or evaluate the code. For build and usage, see the [README](../README.md). For a gentler, beginner-level walk-through, see the [article](article/medium-article.md).

Every behaviour marked **(verified)** was checked by running the server built from this repository (`make`, macOS 27.2, Apple M4 Pro, `./bin/ircserv 6667 pass42`) with raw TCP clients, with irssi 1.4.5, and with the bundled bots. Behaviour without that mark comes from reading the code, and the file and line are given.

- [Overview](#overview)
- [Source map](#source-map)
- [Data structures](#data-structures)
- [Start-up](#start-up)
- [The main loop](#the-main-loop)
- [From bytes to lines](#from-bytes-to-lines)
- [From a line to a command](#from-a-line-to-a-command)
- [Sending replies](#sending-replies)
- [Registration: PASS, NICK, USER](#registration-pass-nick-user)
- [Commands](#commands)
- [The bots](#the-bots)
- [Reply and error codes](#reply-and-error-codes)

---

## Overview

![Classes and files](article/png/08-architecture.png)

```
main()                          src/main.cpp        argument check, signals, loop
 └─ Server::launchServer()      src/Server.cpp      one poll() pass, called in a loop
     ├─ SocketListen()          src/Server.cpp      first call only: socket, bind, listen
     ├─ JoinServer()            src/Server.cpp      accept() a new client
     └─ ReplyToClient()         src/Server.cpp      recv() and buffer
         └─ BufferFeed()        src/Server.cpp      split the buffer into lines
             └─ Client::ParsAndExec()   src/Client.cpp   tokenize, gate, dispatch
                 └─ (this->*DoCmd[cmd])(args)        one member function per command
```

`ircserv` is a single-threaded server built around one `poll()` call. There is one `Server` object (a singleton), one `Client` object per connection, and one `Channel` object per channel. Each IRC command is a member function of `Client`, reached through a map from command name to member-function pointer.

## Source map

| Area | Files | Responsibility |
|---|---|---|
| Entry | `src/main.cpp` | Check `argc`, install `SIGINT`/`SIGPIPE` handling, call `launchServer()` until interrupted |
| Server | `src/Server.cpp`, `inc/Server.hpp` | Singleton, listening socket, `poll()` loop, accept, receive, line splitting, client removal, lookups, logs |
| Client | `src/Client.cpp`, `inc/Client.hpp` | Command table, tokenizer, registration gate, welcome, `QUIT`, `INFO`, reply helpers `ErrorMsgGenrator` and `SendMsg` |
| Registration | `src/Authentication.cpp` | `PASS`, `NICK`, `USER` |
| Channel | `src/Channel.cpp`, `inc/Channel.hpp` | Member, operator and invite lists; mode flags; key, limit, topic |
| Channel commands | `src/join.cpp`, `src/part.cpp`, `src/Kick.cpp`, `src/invite.cpp`, `src/topic.cpp`, `src/mode.cpp` | One file per command |
| Messages | `src/PrivMsg.cpp` | `PRIVMSG` to nicks and channels, `getTargets()` comma splitter |
| Bot commands | `src/BotCmds.cpp` | `DATE`, `BTCPRICE`, `ANONYMSG` on the server side |
| Bots | `bot/*.cpp`, `bot/*.hpp` | A separate client program, `bot/bin/ircbot`, with two personalities: `Emet` and `AnonyMsg` |
| Load test | `tests/test.py` | asyncio script that opens 1000 connections to port 6666 and spams `#general` |
| Containers | `Dockerfile`, `bot/Dockerfile`, `docker-compose.yml` | Server on port 6666 plus both bots |

## Data structures

### `Server` (`inc/Server.hpp`)

| Member | Type | Meaning |
|---|---|---|
| `Instance` | `static Server*` | The single instance, created by `InstanceServer()` and returned by `getInstance()` |
| `SockFd` | `int` | Listening socket |
| `isConnected` | `bool` | Set once the socket is bound; makes `SocketListen()` run only once |
| `Pswd`, `Lport` | `string` | Connection password and port from the command line |
| `LocalTime` | `string` | Start time, shown in reply `003` |
| `ClFds` | `vector<pollfd>` | The array handed to `poll()`. Index 0 is the listening socket |
| `Clients` | `map<int, Client>` | Every connection, keyed by its socket fd. Clients are stored **by value** |
| `Channels` | `map<string, Channel*>` | Every channel, keyed by its exact name, allocated with `new` |

Constants: `SERVER_NAME` is `"IRCserv.1337.ma"`, `VERSION` is `"0.1.0"`, `max_connection` (the `listen()` backlog) is `128`.

### `Client` (`inc/Client.hpp`)

| Member | Meaning |
|---|---|
| `ClntFd` | The client's socket |
| `HstName` | Dotted IPv4 address from `inet_ntoa()` |
| `SrvPss`, `NckName`, `UsrName`, `RlName` | Password given, nickname, username, real name |
| `Regestred` | `true` once `PASS`, `NICK` and `USER` have all succeeded |
| `bff` | Bytes received but not yet split into lines |
| `Msg` | The current line |
| `Cmd` | The current line split into words: `Cmd[0]` is the command |
| `DoCmd` | `map<string, bool (Client::*)(vector<string>)>`: the command table |
| `Chnls` | Names of the channels this client is in |

### `Channel` (`inc/Channel.hpp`)

| Member | Meaning |
|---|---|
| `name`, `topic`, `password`, `limit` | Channel name, topic text, key (`+k`), user limit (`+l`) |
| `members`, `operators`, `invited` | `vector<Client*>`. Operators are also in `members` |
| `privelege` | Struct of four `bool`: `invitOnly` (`+i`), `limit` (`+l`), `password` (`+k`), `topic` (`+t`) |

The pointers in a channel point at the `Client` values inside `Server::Clients`. This is safe while the client exists because nodes of a `std::map` never move. When a client leaves, `RemoveClient()` (`src/Server.cpp:256`) removes it from every channel listed in its `Chnls` before erasing it from the map.

## Start-up

`main()` (`src/main.cpp`) requires exactly two arguments, installs a `SIGINT` handler that sets the global `interpted`, and ignores `SIGPIPE` so a write to a closed socket returns an error instead of killing the process.

`Server::InstanceServer()` (`src/Server.cpp:102`) validates the arguments and exits on error:

- The port must contain only digits and be at least 1024. A port below 1024 is rejected with the message "The port must contain only numbers".
- The password may contain only letters and digits.

The listening socket is created lazily, on the first call to `launchServer()`, by `SocketListen()` (`src/Server.cpp:85`):

1. `SetSockFd()`: `getaddrinfo("0.0.0.0", port)` for IPv4 TCP, then `socket()`, `setsockopt(SO_REUSEADDR)` and `bind()` on the first address that works.
2. `fcntl(SockFd, F_SETFD, O_NONBLOCK)` (`src/Server.cpp:89`).
3. `listen(SockFd, 128)`, then the listening socket is pushed as the first entry of `ClFds` with `events = POLLIN`.

## The main loop

![The main loop](article/png/09-main-loop.png)

`main()` calls `launchServer()` in a `while (!interpted)` loop. Each call (`src/Server.cpp:147`):

1. Calls `poll(&ClFds[0], ClFds.size(), 0)`. A timeout of `0` means `poll()` returns at once.
2. Walks `ClFds` from index 0. For each entry with `POLLIN` in `revents`:
   - the listening socket: `JoinServer()` calls `accept()`, calls the same `fcntl()`, inserts `Client(fd, &addr)` into `Clients`, logs the connection, and appends a `pollfd` for the new fd;
   - any other socket: `ReplyToClient(Clients[fd])`.

Only `POLLIN` is ever requested. Replies are written with `send()` directly from the command handlers.

`SIGINT` sets the flag. The loop finishes its current pass, `main()` deletes the server, and the destructor (`src/Server.cpp:23`) deletes every channel and closes every client socket and the listening socket.

## From bytes to lines

![Line buffering](article/png/10-line-buffer.png)

`ReplyToClient()` (`src/Server.cpp:235`):

1. `recv()` up to 3000 bytes into a zeroed `char Buff[3000]`.
2. If `recv()` returned 0 or less, the client is gone: log it, run `QuitServer()` so channels hear a `QUIT`, then `RemoveClient()`.
3. Otherwise append `Buff` (as a C string, so up to the first NUL byte) to the client's `bff`.
4. If `bff` has no `'\n'` yet, return and wait for more data. This is what makes the subject's `nc` test with Ctrl-D work: pieces of a command are kept until the newline arrives **(verified)**.
5. Otherwise call `BufferFeed(client, bff)`.

`BufferFeed()` (`src/Server.cpp:199`) reads `bff` line by line with `getline(…, '\n')`, strips one trailing `'\r'` (so both `\r\n` and bare `\n` work, **verified**), and for every non-empty line:

- stores it with `setMsgDzeb()` and calls `ParsAndExec()`;
- logs the command;
- if the command was `QUIT`, calls `RemoveClient()` and returns at once.

At the end it sets `bff = ""`.

## From a line to a command

![Command dispatch](article/png/11-dispatch.png)

`Client::ParsAndExec()` (`src/Client.cpp:89`):

1. **Tokenize** with `setCmd()` (`src/Client.cpp:46`): split on spaces, collapse runs of spaces, and at the first `':'` anywhere in the line take the rest of the line as one final argument. `PRIVMSG #a :hi there` becomes `["PRIVMSG", "#a", "hi there"]`. A message prefix sent by a client (`:nick CMD …`) is not supported: a line that starts with `':'` becomes a single argument.
2. **Uppercase** the command word, so `join` and `JOIN` are the same.
3. **Gate**: before registration only `PASS`, `NICK`, `USER` and `QUIT` are allowed. Anything else gets `451 <cmd> :You have not registered` **(verified)**.
4. **Dispatch**: look the command up in `DoCmd`. If found, call it through the member-function pointer; if not, reply `421 <cmd> :Unknown command` **(verified)**.
5. **Finish registration**: if `SrvPss`, `NckName` and `UsrName` are now all set and the client was not yet registered, send the welcome (`001`, `002`, `003`) and set `Regestred`.

The command table is filled in the `Client` constructor (`src/Client.cpp:10`). It has 16 entries:

`PASS NICK USER JOIN PRIVMSG INFO QUIT BTCPRICE ANONYMSG KICK TOPIC MODE INVITE PONG DATE PART`

Adding a command means writing one member function with the signature `bool (vector<string>)` and adding one line to that constructor.

## Sending replies

There are three helpers in `src/Client.cpp`:

| Helper | Output |
|---|---|
| `ErrorMsgGenrator(prefix, suffix, client)` | `prefix + (nick or "*") + suffix + "\r\n"` to one client. Used for every numeric reply, success or error |
| `SendMsg(sender, client, cmd, msg, target)` | `:nick!realname@host cmd target[ :msg]\r\n` to one client |
| `SendMsg(sender, channel, cmd, msg, target)` | The same line to every member of the channel, the sender included |

The message prefix is built from the client's nickname, real name and host (`src/Client.cpp:191` and `:214`).

## Registration: PASS, NICK, USER

![Registration](article/png/07-registration.png)

The three commands can come in any order. The client is registered as soon as all three have succeeded.

**PASS** (`src/Authentication.cpp`, `setSrvPss`). Exactly one argument. Wrong password: `464 :Password incorrect`; the client may try again. After registration: `462 :You may not reregister`. Wrong argument count: `461`.

**NICK** (`setNckName`). Exactly one argument. The first character must be a letter or `_`; the rest letters, digits or one of `[]{}|\_`. There is no length limit. Errors: `431 :No nickname given`, `432 :Erroneus nickname`, `433 :Nickname is already in use`, `461` for extra arguments. The in-use check compares exact strings. When a registered client changes nickname, each of its channels receives `:old!real@host NICK new :#channel`.

**USER** (`setUsrName`). Exactly four arguments after the command: `USER <username> <x> <x> :<real name>`. Stores the username and real name. Errors: `461` (wrong count), `462` after registration.

Welcome sent on registration **(verified)**:

```
:IRCserv.1337.ma 001 alice :Welcome to Kamikazi network, alice
:IRCserv.1337.ma 002 alice :Your host is [IRCserv.1337.ma], running version 0.1.0
:IRCserv.1337.ma 003 alice :This Server[IRCserv.1337.ma] was created on Thu Dec 17 19:53:24 2026
```

No `004`/`005` is sent; irssi accepted the connection anyway **(verified)**.

## Commands

### JOIN (`src/join.cpp`)

`JOIN <#chan>{,<#chan>} [<key>{,<key>}]`. With no argument: `461`.

`joinParser()` splits the channel list and key list on commas into two queues. A channel name must start with `#`, be 2 to 51 characters long, and contain none of NUL, BEL, CR, LF, space, comma or colon; otherwise `476 <name> Bad Channel Name`. Names are case-sensitive: `#Lab` and `#lab` are two channels **(verified)**.

![JOIN checks](article/png/12-join-checks.png)

For each name:

- **New channel** (`initiateChannel`): create it with the joiner as the first member and operator, echo the `JOIN`, then `353 = #chan :@nick` and `366 #chan :End of /NAMES list.`
- **Existing channel**: four checks, in this order, each one ending the attempt for that channel:
  1. key (`lockControll`): channel is `+k` and the next queued key is missing or wrong: `475 … :Cannot join channel (+k) - bad key`. A key is taken from the queue only by a `+k` channel, so keys are matched to locked channels in order, not by position;
  2. limit (`limitControll`): `+l` and members ≥ limit: `471 … :Cannot join channel (+l) - channel is full`;
  3. already a member: `443 … :You are already on that channel`;
  4. invite only (`inviteOnlyControll`): `+i` and not invited: `473 … :Cannot join channel (+i) - You must be invited`. A successful join uses up the invitation.

  If all pass, `joinChannel()` adds the member, broadcasts `:nick!real@host JOIN #chan` to every member (the joiner included), and sends the joiner `353` (operators prefixed with `@`) and `366`. The topic is not sent on join (no `331`/`332`).

### PART (`src/part.cpp`)

`PART <#chan>{,<#chan>} [<reason>{,<reason>}]`. With no argument: `461`. Unknown channel: `403`. Otherwise `Channel::partCommand()` broadcasts `:nick!real@host PART #chan [reason]`, removes the client from the operator and member lists and from its own `Chnls`. If that leaves no operator but some members, the first member becomes operator and a `MODE #chan +o <nick>` is broadcast. An empty channel is deleted.

### PRIVMSG (`src/PrivMsg.cpp`)

`PRIVMSG <target>{,<target>} :<text>`. Exactly three words after tokenizing.

- Missing text: `412 :No text to send`. Missing target: `411 :No recipient given`.
- Target starting with `#`: unknown channel `403`; sender not in the channel `404 :Cannot send to channel`; otherwise the message goes to every member except the sender **(verified)**.
- Any other target: a nickname. Unknown: `401 <nick> :No such nick` **(verified)**.

### KICK (`src/Kick.cpp`)

`KICK <#chan> <nick> [:<reason>]`. Checks in order: argument count (`461`), channel exists (`403`), caller is operator (`482` if a member, `442` if not), target exists (`401`), target is a member (`441`). Then `KICK` is broadcast to the channel, the target included, the target is removed from the channel's lists and the channel from the target's `Chnls`, and an empty channel is deleted **(verified)**.

### INVITE (`src/invite.cpp`)

`INVITE <nick> <#chan>`. Checks: argument count (`461`), nick exists (`401`), channel exists (`403`), caller is operator (`482`, required even when the channel is not `+i`), target not already a member (`443 :Is already on channel`, **verified with irssi**). Then the target is added to `invited`, receives `:inviter!real@host INVITE <nick> <#chan>`, and the caller gets `341 <nick> <#chan>` **(verified)**.

### TOPIC (`src/topic.cpp`)

The handler is picked from a three-entry function-pointer table by argument count (`src/topic.cpp:85`):

- `TOPIC` alone: `461`.
- `TOPIC #chan`: if the caller is a member, `331 … :No topic is set` or `332 … :<topic>` **(verified)**. Non-member or unknown channel: `403`.
- `TOPIC #chan :<text>`: the caller must be a member (`482 … :You're not on the channel`) and, if `+t` is set, an operator (`482 … :You're not channel operator`). `:` alone clears the topic. The change is broadcast to every member.

`Channel::setTopic()` also turns on the `+t` flag (`src/Channel.cpp:194`), so after the first topic change only operators can change it again **(verified: `MODE #t` answers `324 op1 #t +t`)**.

### MODE (`src/mode.cpp`)

![MODE parsing](article/png/13-mode-parser.png)

`MODE <#chan> [<modestring> [<args>…]]`.

- No modestring: `324 <nick> <#chan> +<flags>` with the set flags from `itkl`, no arguments **(verified)**.
- Target is not an existing channel: `403 :No such channel`. User modes are not supported; irssi's automatic `MODE <nick> +i` after connecting gets `403` **(verified)**.
- Caller not operator: `482` **(verified)**.

`getOperations()` reads the modestring and pushes `(sign, flag)` pairs into a queue. `s` and `n` are accepted and ignored; any other unknown letter gets `501 :Unknown MODE flag`. `modeSelector()` then handles each pair, taking arguments from the rest of the line in order:

| Flag | `+` | `-` |
|---|---|---|
| `i` | set invite-only | clear |
| `t` | only operators may change the topic | clear |
| `k <key>` | set key; ignored if a key is already set | clear, only if `<key>` matches, else `475` |
| `o <nick>` | make a member operator (`442` if not a member) | remove operator |
| `l <n>` | set limit with `atoll()` | clear (takes no argument) |

Each change that takes effect is broadcast as its own `MODE` line, for example `:op1!real@host MODE #t +k sekret` **(verified)**.

### QUIT (`src/Client.cpp:147`)

For each channel of the client: broadcast `:nick!real@host QUIT Quit :<reason>`, and if the client was the only operator and others remain, make another member operator and broadcast `MODE #chan +o <nick>` **(verified)**. `BufferFeed()` then calls `RemoveClient()`. A connection that closes without `QUIT` goes through the same `QuitServer()` and `RemoveClient()` from `ReplyToClient()`.

### PONG, PING, INFO

`PONG` is accepted and ignored. `PING` is not in the dispatch table. `INFO` (custom) lists the caller's channels, whether the caller is operator in each, and the members.

## The bots

![The whole system](article/png/14-whole-system.png)

`bot/bin/ircbot <host> <port> <password> <type>` (built with `make bot`, links `-lcurl`) connects with `getaddrinfo()`/`connect()`, sends `PASS`, `NICK`, `USER`, checks that the first reply contains `001`, then reads in a blocking loop and calls the virtual `botReply()`.

| Type | Nickname | Class | What it does |
|---|---|---|---|
| `1` | `Emet` | `Informer` | Answers `DATE` with `ctime()`, and `BTCPRICE` with a price fetched from `api.coindesk.com` through libcurl |
| `2` | `AnonyMsg` | `PrvMsg` | Must be connected for `ANONYMSG` to work |

On the server side (`src/BotCmds.cpp`):

- `DATE` and `BTCPRICE` look for a client named `Emet` and forward the request to it. The bot answers with a `PRIVMSG` to the user. Verified with `DATE`: `:Emet!Emet@127.0.0.1 PRIVMSG carol :Thu Dec 17 20:06:14 2026`. `BTCPRICE` was not tested, because it calls an outside web API.
- `ANONYMSG <nick> :<text>` looks for a client named `AnonyMsg` and, if it is there, the **server** sends the text to each target with `AnonyMsg`'s prefix: `:AnonyMsg!AnonyMsg@127.0.0.1 PRIVMSG dave :you left your laptop open` **(verified)**. The bot process itself is not sent the request.
- If the bot is not connected: `IRCserv.1337.ma 401 carol:Currently out of Service` **(verified)**.

A bot is recognised by its nickname.

`docker-compose.yml` builds the server (port 6666, password `password`) and both bots.

## Reply and error codes

Numeric replies the server sends, and where:

| Code | Text | Sent by |
|---|---|---|
| 001–003 | Welcome, host, creation date | registration |
| 324 | channel modes | MODE query |
| 331 / 332 | no topic / topic | TOPIC query |
| 341 | inviting | INVITE |
| 353 / 366 | names list / end of names | JOIN |
| 400 | Invalid Command forma | DATE, BTCPRICE with arguments |
| 401 | No such nick | PRIVMSG, KICK, INVITE, MODE +o, bots offline |
| 403 | No such channel | PRIVMSG, PART, KICK, INVITE, TOPIC, MODE |
| 404 | Cannot send to channel | PRIVMSG to a channel you are not in |
| 411 / 412 | No recipient / no text | PRIVMSG, ANONYMSG |
| 421 | Unknown command | any command not in `DoCmd` |
| 431 / 432 / 433 | no nick / bad nick / nick in use | NICK |
| 441 | They aren't on that channel | KICK |
| 442 | You're not on that channel | KICK, MODE +o |
| 443 | already on channel | JOIN, INVITE |
| 451 | You have not registered | any command before registration except PASS, NICK, USER, QUIT |
| 461 | Not enough / too many parameters | most commands |
| 462 | You may not reregister | PASS, USER after registration |
| 464 | Password incorrect | PASS |
| 471 / 473 / 475 / 476 | full / invite only / bad key / bad channel name | JOIN (475 also MODE -k) |
| 482 | You're not channel operator | KICK, TOPIC, MODE, INVITE |
| 501 | Unknown MODE flag | MODE |
