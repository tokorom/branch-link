#include "BranchLinkLineEditor.h"

#include <histedit.h>
#include <locale.h>
#include <pthread.h>
#include <signal.h>
#include <string.h>

struct Prompt {
    const char *label;
    const char *initial_value;
};

static char *prompt_label(EditLine *editor) {
    void *data = NULL;
    el_get(editor, EL_CLIENTDATA, &data);
    return (char *)((struct Prompt *)data)->label;
}

static unsigned char insert_initial_value(EditLine *editor, int character) {
    (void)character;
    void *data = NULL;
    el_get(editor, EL_CLIENTDATA, &data);
    struct Prompt *prompt = data;
    if (prompt->initial_value == NULL) {
        return CC_NORM;
    }
    int result = el_insertstr(editor, prompt->initial_value);
    prompt->initial_value = NULL;
    return result == 0 ? CC_REFRESH : CC_FATAL;
}

enum BranchLinkLineEditorStatus branchlink_read_edited_line(
    const char *label, const char *initial_value, char **line) {
    *line = NULL;
    locale_t utf8 = newlocale(LC_CTYPE_MASK, "UTF-8", NULL);
    if (utf8 == NULL) {
        return BRANCHLINK_EDITOR_FAILED;
    }

    // Swift concurrency workers can have terminal signals blocked.
    sigset_t signals;
    sigset_t previous_signals;
    sigemptyset(&signals);
    sigaddset(&signals, SIGINT);
    sigaddset(&signals, SIGQUIT);
    sigaddset(&signals, SIGTSTP);
    sigaddset(&signals, SIGWINCH);
    if (pthread_sigmask(SIG_UNBLOCK, &signals, &previous_signals) != 0) {
        freelocale(utf8);
        return BRANCHLINK_EDITOR_FAILED;
    }

    locale_t previous = uselocale(utf8);
    EditLine *editor = el_init("branchlink", stdin, stderr, stderr);
    struct Prompt prompt = {label, initial_value};
    enum BranchLinkLineEditorStatus status = BRANCHLINK_EDITOR_FAILED;

    if (editor != NULL &&
        el_set(editor, EL_CLIENTDATA, &prompt) == 0 &&
        el_set(editor, EL_PROMPT, prompt_label) == 0 &&
        el_set(editor, EL_SIGNAL, 1) == 0 &&
        el_set(editor, EL_EDITOR, "emacs") == 0 &&
        el_set(editor, EL_ADDFN, "insert-initial-value", "Insert the initial value", insert_initial_value) == 0 &&
        el_set(editor, EL_BIND, "^]", "insert-initial-value", (const char *)NULL) == 0) {
        // el_gets resets its buffer when it starts. Queue the insertion for after that reset.
        el_push(editor, "\x1d");
        int count;
        const char *value = el_gets(editor, &count);
        if (value == NULL) {
            status = BRANCHLINK_EDITOR_EOF;
        } else {
            *line = strdup(value);
            if (*line != NULL) {
                status = BRANCHLINK_EDITOR_OK;
            }
        }
    }

    if (editor != NULL) {
        el_end(editor);
    }
    uselocale(previous);
    freelocale(utf8);
    pthread_sigmask(SIG_SETMASK, &previous_signals, NULL);
    return status;
}
