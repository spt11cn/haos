//go:build linux

package main

import "syscall"

// detach 让 wg-ota 脱离代理进程（setsid），避免把 OTA 跟着 proxy 的进程组一起被杀
func detach() *syscall.SysProcAttr { return &syscall.SysProcAttr{Setsid: true} }
