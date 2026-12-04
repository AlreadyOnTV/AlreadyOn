//go:build windows

// Platform: Windows native CPU, memory, process and network interfaces.
package winsys

import (
	"errors"
	"fmt"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
)

var (
	kernel32                 = windows.NewLazySystemDLL("kernel32.dll")
	ntdll                    = windows.NewLazySystemDLL("ntdll.dll")
	procGetSystemTimes       = kernel32.NewProc("GetSystemTimes")
	procGlobalMemoryStatusEx = kernel32.NewProc("GlobalMemoryStatusEx")
	procNtSuspendProcess     = ntdll.NewProc("NtSuspendProcess")
	procNtResumeProcess      = ntdll.NewProc("NtResumeProcess")
)

// filetime converts a FILETIME interval count to 100 ns units.
func filetime(t windows.Filetime) uint64 { return uint64(t.HighDateTime)<<32 | uint64(t.LowDateTime) }

// SystemTimes returns cumulative busy and total CPU time across all processors
// in 100 ns units. Windows kernel time includes idle time, which is removed.
func SystemTimes() (busy, total uint64, err error) {
	var idle, kernel, user windows.Filetime
	r, _, e := procGetSystemTimes.Call(uintptr(unsafe.Pointer(&idle)), uintptr(unsafe.Pointer(&kernel)), uintptr(unsafe.Pointer(&user)))
	if r == 0 {
		return 0, 0, fmt.Errorf("GetSystemTimes: %w", e)
	}
	total = filetime(kernel) + filetime(user)
	if i := filetime(idle); i <= total {
		busy = total - i
	}
	return busy, total, nil
}

// ProcessorTime is one logical processor's cumulative time in 100 ns units.
type ProcessorTime struct{ Idle, Total uint64 }

// systemProcessorPerformanceInformation mirrors
// SYSTEM_PROCESSOR_PERFORMANCE_INFORMATION (48 bytes on 64-bit Windows).
type systemProcessorPerformanceInformation struct {
	IdleTime, KernelTime, UserTime, DpcTime, InterruptTime int64
	InterruptCount                                         uint32
	_                                                      uint32
}

// ProcessorTimes returns per-processor times for the calling thread's
// processor group (up to 64 logical processors, which covers typical hosts).
func ProcessorTimes() ([]ProcessorTime, error) {
	const systemProcessorPerformanceInformationClass = 8
	buf := make([]systemProcessorPerformanceInformation, 256)
	var n uint32
	size := uint32(len(buf)) * uint32(unsafe.Sizeof(buf[0]))
	if err := windows.NtQuerySystemInformation(systemProcessorPerformanceInformationClass, unsafe.Pointer(&buf[0]), size, &n); err != nil {
		return nil, fmt.Errorf("NtQuerySystemInformation: %w", err)
	}
	buf = buf[:n/uint32(unsafe.Sizeof(buf[0]))]
	out := make([]ProcessorTime, len(buf))
	for i, p := range buf {
		out[i] = ProcessorTime{Idle: uint64(p.IdleTime), Total: uint64(p.KernelTime + p.UserTime)}
	}
	return out, nil
}

type memoryStatusEx struct {
	Length                                     uint32
	MemoryLoad                                 uint32
	TotalPhys, AvailPhys                       uint64
	TotalPageFile, AvailPageFile               uint64
	TotalVirtual, AvailVirtual, AvailExtendedV uint64
}

// Memory returns available and total physical memory in bytes.
func Memory() (available, total uint64, err error) {
	m := memoryStatusEx{Length: uint32(unsafe.Sizeof(memoryStatusEx{}))}
	r, _, e := procGlobalMemoryStatusEx.Call(uintptr(unsafe.Pointer(&m)))
	if r == 0 {
		return 0, 0, fmt.Errorf("GlobalMemoryStatusEx: %w", e)
	}
	return m.AvailPhys, m.TotalPhys, nil
}

// ProcessCPU returns user plus kernel CPU time consumed by a process.
func ProcessCPU(pid int) (time.Duration, error) {
	h, err := windows.OpenProcess(windows.PROCESS_QUERY_LIMITED_INFORMATION, false, uint32(pid))
	if err != nil {
		return 0, err
	}
	defer windows.CloseHandle(h)
	var created, exited, kernel, user windows.Filetime
	if err := windows.GetProcessTimes(h, &created, &exited, &kernel, &user); err != nil {
		return 0, err
	}
	return time.Duration(filetime(kernel)+filetime(user)) * 100, nil
}

// SuspendProcess and ResumeProcess pause every thread of a process, matching
// SIGSTOP/SIGCONT on Linux. Suspension counts nest, so calls must be paired.
func SuspendProcess(pid int) error { return processCall(procNtSuspendProcess, pid) }
func ResumeProcess(pid int) error  { return processCall(procNtResumeProcess, pid) }

// SetVeryLowIOPriority gives a process background I/O priority, the
// counterpart of Linux ionice -c 3 (ProcessIoPriority = IoPriorityVeryLow).
func SetVeryLowIOPriority(pid int) error {
	const processIoPriority, ioPriorityVeryLow = 33, 0
	h, err := windows.OpenProcess(windows.PROCESS_SET_INFORMATION, false, uint32(pid))
	if err != nil {
		return err
	}
	defer windows.CloseHandle(h)
	priority := uint32(ioPriorityVeryLow)
	return windows.NtSetInformationProcess(h, processIoPriority, unsafe.Pointer(&priority), uint32(unsafe.Sizeof(priority)))
}

func processCall(proc *windows.LazyProc, pid int) error {
	const processSuspendResume = 0x0800
	h, err := windows.OpenProcess(processSuspendResume, false, uint32(pid))
	if err != nil {
		return err
	}
	defer windows.CloseHandle(h)
	if status, _, _ := proc.Call(uintptr(h)); status != 0 {
		return fmt.Errorf("%s: NTSTATUS 0x%08x", proc.Name, status)
	}
	return nil
}

// KillChildrenOnExit places the current process in a job object that
// terminates every descendant when the server exits or crashes, the Windows
// counterpart of Linux Pdeathsig for FFmpeg children.
func KillChildrenOnExit() error {
	job, err := windows.CreateJobObject(nil, nil)
	if err != nil {
		return err
	}
	info := windows.JOBOBJECT_EXTENDED_LIMIT_INFORMATION{}
	// BREAKAWAY_OK lets an in-app restart launch its replacement outside the job.
	info.BasicLimitInformation.LimitFlags = windows.JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE | windows.JOB_OBJECT_LIMIT_BREAKAWAY_OK
	if _, err := windows.SetInformationJobObject(job, windows.JobObjectExtendedLimitInformation, uintptr(unsafe.Pointer(&info)), uint32(unsafe.Sizeof(info))); err != nil {
		windows.CloseHandle(job)
		return err
	}
	// The handle intentionally stays open for the process lifetime.
	if err := windows.AssignProcessToJobObject(job, windows.CurrentProcess()); err != nil {
		windows.CloseHandle(job)
		return err
	}
	return nil
}

// Interface is the default-route network adapter and its cumulative octets.
type Interface struct {
	Name   string
	Rx, Tx uint64
}

// DefaultInterface picks the operational, non-loopback adapter with a gateway
// and the lowest IPv4 metric (then IPv6), mirroring the Linux route choice.
// A host without a default route returns an empty Name and no error.
func DefaultInterface() (Interface, error) {
	size := uint32(16 << 10)
	var buf []byte
	for range 3 {
		buf = make([]byte, size)
		err := windows.GetAdaptersAddresses(windows.AF_UNSPEC, windows.GAA_FLAG_INCLUDE_GATEWAYS|windows.GAA_FLAG_SKIP_ANYCAST|windows.GAA_FLAG_SKIP_MULTICAST|windows.GAA_FLAG_SKIP_DNS_SERVER, 0, (*windows.IpAdapterAddresses)(unsafe.Pointer(&buf[0])), &size)
		if err == nil {
			break
		}
		if !errors.Is(err, windows.ERROR_BUFFER_OVERFLOW) {
			return Interface{}, fmt.Errorf("GetAdaptersAddresses: %w", err)
		}
		buf = nil
	}
	if buf == nil {
		return Interface{}, errors.New("GetAdaptersAddresses: buffer overflow")
	}
	var best *windows.IpAdapterAddresses
	bestMetric := ^uint64(0)
	for a := (*windows.IpAdapterAddresses)(unsafe.Pointer(&buf[0])); a != nil; a = a.Next {
		if a.OperStatus != windows.IfOperStatusUp || a.IfType == windows.IF_TYPE_SOFTWARE_LOOPBACK || a.FirstGatewayAddress == nil {
			continue
		}
		metric := uint64(a.Ipv4Metric)
		if metric == 0 {
			metric = 1<<32 + uint64(a.Ipv6Metric)
		}
		if metric < bestMetric {
			best, bestMetric = a, metric
		}
	}
	if best == nil {
		return Interface{}, nil
	}
	row := windows.MibIfRow2{InterfaceLuid: best.Luid}
	if err := windows.GetIfEntry2Ex(windows.MibIfEntryNormal, &row); err != nil {
		return Interface{}, fmt.Errorf("GetIfEntry2Ex: %w", err)
	}
	return Interface{Name: windows.UTF16PtrToString(best.FriendlyName), Rx: row.InOctets, Tx: row.OutOctets}, nil
}
