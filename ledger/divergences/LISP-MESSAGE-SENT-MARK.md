## Observable by a package

| # | mechanism | GNU | romacs | why |
|---|---|---|---|---|
| LISP-MESSAGE-SENT-MARK | when `message-sent-message-via` names a message sent by mail | `message-send-mail` adds `mail` once the message has gone, so code run while it is encoded and sent, such as `message-header-hook`, finds the draft unsent. | `message-send-via-mail` has `mail` there from its start, and takes it out again when the send fails. After a send, and in a direct call of `message-send-mail`, all is as in GNU. `test/romacs/lisp/romacs-agent-mail-tests.el` (`romacs-agent-mail-send-refuses-a-draft-the-user-is-sending`), `test/romacs/lisp/mail/romacs-mail-tests.el` (`romacs-mail-message-marks-each-send-once`) | Signing waits, and in Romacs another turn runs then: an agent asked to send the same draft would send it twice. | <!-- symbols: message-send-via-mail, message-sent-message-via --> |
