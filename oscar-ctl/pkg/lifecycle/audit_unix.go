//go:build !windows

package lifecycle

import (
	"context"
	"fmt"
	"os/exec"
	"time"
)

func emitBreakGlassAuditEvent(user, actor string) {
	if _, err := exec.LookPath("logger"); err != nil {
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, "logger", "-p", "authpriv.notice", "-t", "oscar-security",
		fmt.Sprintf("BREAK_GLASS_PASSWORD_RESET user=%s actor=%s", user, actor))
	cmd.Stdin = nil
	_ = cmd.Run()
}
