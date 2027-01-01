"""Steps and result checks for the agent and relay MCP tours."""
import json
from pathlib import Path

TREE = Path(__file__).resolve().parents[3]

# The relay tour below calls these without a parent session.  The gnosis
# workflow uses its own database.  romacs-agent-{mail,term,settle,watch}-tests.el
# cover indexed mail, terminal I/O, authorized settlement and scheduled prompts.
# Each entry gives arguments, expected error flag and required answer text.
GNOSIS_TOOLS = ('gnosis_cards', 'gnosis_content', 'gnosis_model', 'gnosis_study', 'gnosis_tutor')
RELAY_ONLY = {
    **{name: ({'action': 'tour'}, True, f'Unknown {name} action: tour') for name in GNOSIS_TOOLS},
    'library': ({'action': 'search', 'query': 'type:book "Tour guide"'}, False, '"items":[]'),
    'mail_attachment': ({}, True, 'Specify message, as mail_search or mail_read gave it'),
    'mail_contacts': ({}, False, '"contacts":[]'),
    'mail_draft': ({}, False, '"draft":'),
    'mail_read': ({}, True, 'Specify thread or message'),
    'mail_search': ({}, False, '"total":0'),
    'mail_send': ({'dry_run': True}, True, 'Message has no recipients'),
    'mail_status': ({}, False, '"accounts":[]'),
    'mail_sync': ({'dry_run': True}, False, '"dry_run":true'),
    'mail_tag': ({'dry_run': True}, True, 'Specify action, add, or remove tags'),
    'term_list': ({}, False, '[]'),
    'term_open': ({'shell': '/bin/sh', 'cwd': '~/'}, False, '"running":true'),
    'term_run': ({'command': ':'}, True, 'Give buffer or session'),
    **{name: ({}, True, 'Give buffer or session') for name in ('term_read', 'term_send', 'term_wait')},
    'romacs_settle': ({}, True, 'Only a running root session can settle itself'),
    'romacs_task_schedule': ({'action': 'list'}, True, 'An agent session is required'),
}

# A restart ends the server (restart workflow).  Attaching needs a chat
# and romacs_dev_check needs a source tree (romacs-agent-attach-tests.el and
# romacs-mcp-dev-tests.el).  The relay also exercises their refusals.
ELSEWHERE = {'romacs_restart_request', 'romacs_restart', 'romacs_attach', 'romacs_dev_check', *RELAY_ONLY}


def tour_pdf():
    """A PDF of one page that says `A kidney page'."""
    content = b'BT /F1 24 Tf 72 700 Td (A kidney page) Tj ET'
    objects = [b'<< /Type /Catalog /Pages 2 0 R >>', b'<< /Type /Pages /Kids [3 0 R] /Count 1 >>',
               b'<< /Type /Page /Parent 2 0 R /MediaBox [0 0 600 800] /Contents 4 0 R'
               b' /Resources << /Font << /F1 5 0 R >> >> >>',
               b'<< /Length %d >>\nstream\n%s\nendstream' % (len(content), content),
               b'<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>']
    out, offsets = b'%PDF-1.4\n', []
    for number, body in enumerate(objects, 1):
        offsets.append(len(out))
        out += b'%d 0 obj\n%s\nendobj\n' % (number, body)
    table = b''.join(b'%010d 00000 n \n' % offset for offset in offsets)
    return out + (b'xref\n0 %d\n0000000000 65535 f \n%strailer\n<< /Size %d /Root 1 0 R >>\nstartxref\n%d\n%%%%EOF\n'
                  % (len(objects) + 1, table, len(objects) + 1, len(out)))


# The page browser_open answers with, which the browser steps after it act on.
OPENED_PAGE = '<the page browser_open returned>'
RESEARCH = {
    'romacs_research_record': {'kind': 'finding', 'text': 'Tour finding', 'evidence': 'Tour trace'},
    'romacs_research_search': {'query': 'tour finding'},
    'romacs_research_read': {'id': '<the id romacs_research_record returned>'},
}


def browser_ready():
    """Whether the browser tools can run here: the system's CEF, which the
    browser helper Romacs ships loads, where `romacs-browser-cef-path' looks
    by default.  Without it they are left out."""
    return any(Path(d, 'libcef.so').exists() for d in ('/usr/lib/cef', '/usr/lib64/cef', '/usr/local/lib/cef'))


def tour_web(work):
    """Two local pages that link each other: the first file:// URL."""
    (work / 'tour-two.html').write_text('<!doctype html><title>Tour two</title><p>the second page</p>'
                                        '<a href="tour.html">back home</a>')
    (work / 'tour.html').write_text('<!doctype html><title>Tour</title><p>a toured page</p>'
                                    '<a href="tour-two.html">to two</a>')
    return (work / 'tour.html').resolve().as_uri()


def browser_tour(url):
    """The browser tools' steps: open a local page, read it, follow its link
    (the answer waits for the page the click loads), come back, show it,
    look at it, script it, and close it."""
    return [
        ('browser_open', {'url': url}, lambda t: '"title":"Tour"' in t and '"page"' in t),
        ('browser_pages', {}, lambda t: 'tour.html' in t),
        ('browser_snapshot', {'page': OPENED_PAGE}, lambda t: 'a toured page' in t and '"elements":"0 link ' in t),
        ('browser_act', {'page': OPENED_PAGE, 'ref': 0, 'action': 'click'}, lambda t: '"title":"Tour two"' in t),
        ('browser_navigate', {'page': OPENED_PAGE, 'go': 'back'}, lambda t: '"title":"Tour"' in t),
        ('browser_show', {'page': OPENED_PAGE}, lambda t: 'tour.html' in t),
        ('browser_screenshot', {'page': OPENED_PAGE}, lambda t: '"path"' in t and '.png' in t),
        ('browser_eval', {'page': OPENED_PAGE, 'expression': 'document.title'}, lambda t: '"value":"Tour"' in t),
        ('browser_cdp', {'page': OPENED_PAGE, 'method': 'Runtime.evaluate',
                         'params': {'expression': '6*7', 'returnByValue': True}}, lambda t: '42' in t),
        ('browser_close', {'page': OPENED_PAGE}, lambda t: '"closed":true' in t),
    ]


def operation_steps(work, registry):
    """Call every declared operation with a fixture, in dependency order."""
    path = str(work / 'tour.pdf')
    examples = {
        ('library', 'add'): ({'path': path, 'title': 'Tour guide', 'type': 'book'}, '[[library:'),
        ('library', 'tag'): ({'path': path, 'add': ['travel']}, '"travel"'),
        ('library', 'search'): ({'query': 'type:book tag:travel "Tour guide"'}, '"Tour guide"'),
        ('library', 'get'): ({'path': path}, '[[library:'),
        ('library', 'open'): ({'path': path}, '"Tour guide"'),
    }
    declared = {(subject, action) for subject, actions in registry for action in actions}
    if declared != examples.keys():
        raise AssertionError(f'operations without fixtures: {declared - examples.keys()}, '
                             f'missing from registry: {examples.keys() - declared}')
    return [(subject, {'action': action, **args}, lambda text, want=want: want in text)
            for (subject, action), (args, want) in examples.items()]


def step_key(tool, args):
    """Distinguish operations sharing a tool in the tour's results."""
    return f"{tool} {args['action']}" if 'action' in args else tool


def tour(work, delegate_target, registry):
    page = str(work / 'tour.txt')
    (work / 'tour.pdf').write_bytes(tour_pdf())
    return (browser_tour(tour_web(work)) if browser_ready() else []) + [
        ('romacs_identity', {}, lambda t: '"instance"' in t),
        ('romacs_eval', {'code': '(+ 1 2)'}, lambda t: t.strip() == '3'),
        ('romacs_help', {}, lambda t: t.startswith('core:') and 'romacs_delegate_task' in t),
        ('romacs_help', {'query': 'restart'}, lambda t: t.startswith('* Restarting') and 'romacs-restart' in t),
        ('romacs_research_record', RESEARCH['romacs_research_record'], lambda t: '"id"' in t),
        ('romacs_research_search', RESEARCH['romacs_research_search'], lambda t: 'Tour finding' in t),
        ('romacs_research_read', RESEARCH['romacs_research_read'], lambda t: 'Tour trace' in t),
        ('romacs_buffer_list', {'offset': 0, 'limit': 32}, lambda t: '"notes"' in t),
        ('romacs_buffer_read', {'name': 'notes', 'start': 1, 'maxChars': 100}, lambda t: 'alpha beta' in t),
        ('romacs_buffer_edit', {'name': 'notes', 'edits': [{'start': 1, 'end': 6, 'text': 'ALPHA'}]}, lambda t: '"tick"' in t),
        ('romacs_visit', {'path': page}, lambda t: '"tour.txt"' in t),
        ('romacs_file_write', {'path': page, 'text': 'written by the tour\n', 'save': True}, lambda t: '"saved":true' in t),
        *operation_steps(work, registry),
        ('document_open', {'file': str(work / 'tour.pdf'), 'page': 1, 'mark': 'kidney'}, lambda t: '"marked":1' in t),
        ('document_view', {}, lambda t: '"tour.pdf"' in t or 'tour.pdf' in t),
        ('document_read', {'file': str(work / 'tour.pdf'), 'pages': '1'}, lambda t: 'kidney' in t),
        ('document_page_image', {'file': str(work / 'tour.pdf'), 'page': 1, 'rect': [0, 50, 400, 150], 'words': True},
         lambda t: '"path"' in t and '"area"' in t and 'kidney' in t),
        ('document_search', {'file': str(work / 'tour.pdf'), 'text': 'kidney'}, lambda t: '"snippet"' in t),
        ('document_outline', {'file': str(work / 'tour.pdf')}, lambda t: '"headings"' in t),
        ('document_note', {'file': str(work / 'tour.pdf'), 'page': 1, 'quote': 'kidney', 'note': 'toured'}, lambda t: '"found":true' in t),
        ('document_notes', {'file': str(work / 'tour.pdf')}, lambda t: 'toured' in t),
        ('document_mark', {'file': str(work / 'tour.pdf')}, lambda t: '"page"' in t),
        ('romacs_observe', {'maxRows': 5}, lambda t: len(t) > 2),
        ('romacs_context', {}, lambda t: '"context"' in t and '"domains"' in t),
        ('romacs_send_keys', {'keys': 'C-f'}, lambda t: True),
        ('romacs_wait_idle', {'timeout': 5}, lambda t: True),
        ('romacs_call_outcome', {'id': 1}, lambda t: '"outcome"' in t),
        ('romacs_restart_status', {}, lambda t: '"state"' in t and '"request"' in t),
        ('romacs_orchestrator_capabilities', {}, lambda t: '"codex"' in t and '"providers"' in t),
        ('romacs_limits', {}, lambda t: '"harnesses"' in t),
        ('romacs_dev_guide', {'query': 'car'}, lambda t: 'car' in t),
        ('romacs_lint', {'code': '(car)', 'image': ['car']},
         lambda t: {'arity', 'image'} <= {f['rule'] for f in json.loads(t)['findings']}),
        # This session's errors and slow commands, grouped: an answer even with no usage log.
        ('romacs_usage_query', {}, lambda t: '"errors"' in t and '"slow"' in t and '"noise"' in t),
        # A plan of loading one Lisp file: what it would do, nothing loaded.
        ('romacs_live_update', {'files': [str(work / 'tour-live.el')], 'plan': True},
         lambda t: '"plan":true' in t and 'tour-live.el' in t),
        # This tree's runner on a library with no suites: it runs, and says so.
        ('romacs_live_test', {'worktree': str(TREE), 'modules': ['romacs-live-tour-none']},
         lambda t: 'No suite ran for romacs-live-tour-none' in t and '"passed":false' in t),
        ('romacs_option_search', {'query': 'kill-ring'}, lambda t: 'kill-ring-max' in t),
        ('romacs_option_describe', {'name': 'kill-ring-max'}, lambda t: 'kill-ring-max' in t),
        ('romacs_option_set', {'name': 'kill-ring-max', 'value': '61'}, lambda t: '61' in t),
        # Saved in the live image, never in a file.
        ('romacs_option_save', {'name': 'kill-ring-max', 'value': '62'},
         lambda t: '62' in t and '"persists":"image"' in t),
        # Refused, and says why: checked before delegation so a wake from the
        # delegated task's follow-up turn cannot deliver a message first.
        ('romacs_task_reply', {'messageId': 'm-none', 'text': 'hello'},
         lambda t: 'No message m-none' in t and 'no received message ids' in t),
        ('romacs_delegate_task', {'task': delegate_target['task'], 'role': 'review', 'mode': 'wait',
                                  'target': delegate_target['target'], 'clientRequestId': 'tour-review'},
         lambda t: '"completed"' in t and 'APPROVE' in t),
        ('romacs_task_status', {'taskId': '<the taskId romacs_delegate_task returned>'}, lambda t: '"completed"' in t),
        ('romacs_task_read', {'taskId': '<the same taskId>', 'view': 'activity'}, lambda t: '"items"' in t),
        ('romacs_task_messages', {}, lambda t: '"messages"' in t and '"incomplete":false' in t),
        ('romacs_task_objective', {'objective': 'Tour the tools'}, lambda t: '"objective":"Tour the tools"' in t),
        ('romacs_task_list', {}, lambda t: '"tasks"' in t),
        ('romacs_task_watch', {'taskId': '<the same taskId>', 'file': 'tour.txt', 'stop': True}, lambda t: '"watching":[]' in t),
        ('romacs_task_switch', {'taskId': '<the same taskId>', 'effort': 'low'}, lambda t: '"taskId"' in t),
        ('romacs_task_send', {'taskId': '<the same taskId>', 'message': 'say again'}, lambda t: '"taskId"' in t),
        ('romacs_task_renew', {'taskId': '<the same taskId>', 'why': 'the tour'}, lambda t: '"taskId"' in t),
        # Its own task already: adopting it again sets its wake rule.
        ('romacs_task_adopt', {'taskId': '<the same taskId>', 'wake': 'end'},
         lambda t: '"previousParent"' in t and '"wake":"end"' in t),
        ('romacs_orchestration_issues', {'hours': 1}, issues_summary),
        # Refused, and says why: the tour's task asked nothing.
        ('romacs_task_answer', {'taskId': '<the same taskId>', 'requestId': 'r-none'},
         lambda t: 'No such approval request' in t),
        ('romacs_task_cancel', {'taskId': '<the same taskId>'}, lambda t: '"cancelled"' in t),
    ]


# Tour steps whose call is refused, its refusal checked.
REFUSED_IN_TOUR = {'romacs_task_reply', 'romacs_task_answer'}


def issues_summary(text):
    """Whether TEXT is romacs_orchestration_issues's summary: how many, by
    kind, and where they are logged."""
    try:
        summary = json.loads(text)
    except ValueError:
        return False
    return (isinstance(summary, dict) and isinstance(summary.get('total'), int)
            and isinstance(summary.get('kinds'), list) and isinstance(summary.get('log'), str))


def missing_tools(offered, checked) -> list[str]:
    """Report untested tools, including new ones in existing tool families."""
    unavailable = set() if browser_ready() else {name for name, _, _ in browser_tour(None)}
    return sorted(set(offered) - {key.split()[0] for key in checked} - ELSEWHERE - unavailable)
