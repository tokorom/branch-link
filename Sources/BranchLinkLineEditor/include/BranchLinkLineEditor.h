#pragma once

enum BranchLinkLineEditorStatus {
    BRANCHLINK_EDITOR_OK,
    BRANCHLINK_EDITOR_EOF,
    BRANCHLINK_EDITOR_FAILED,
};

// On success, the caller owns the returned line and must free it.
enum BranchLinkLineEditorStatus branchlink_read_edited_line(
    const char *label, const char *initial_value, char **line);
