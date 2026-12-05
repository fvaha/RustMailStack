#!/usr/bin/env python3
"""Send one message with an executable attachment through the local MTA.

Used by the container tests: the attachment-inspection hook must refuse the
message at DATA, which is what prints `rejected 550`. Standard library only.
"""
import smtplib
import sys
from email.message import EmailMessage

domain = sys.argv[1] if len(sys.argv) > 1 else "localhost"
subject = sys.argv[2] if len(sys.argv) > 2 else "xray probe"

msg = EmailMessage()
msg["From"] = f"admin@{domain}"
msg["To"] = f"admin@{domain}"
msg["Subject"] = subject
msg.set_content("mailxray container probe")
msg.add_attachment(
    b"\x7fELF\x02\x01\x01\x00" * 4,
    maintype="application",
    subtype="octet-stream",
    filename="setup.exe",
)

try:
    with smtplib.SMTP("127.0.0.1", 25, timeout=30, local_hostname="probe.test") as s:
        s.ehlo()
        s.send_message(msg)
    print("accepted")
except smtplib.SMTPDataError as e:
    err = e.smtp_error
    detail = err.decode(errors="replace") if isinstance(err, bytes) else str(err)
    print("rejected", e.smtp_code, detail[:120])
except Exception as e:  # noqa: BLE001 - the test prints whatever happened
    print("error", type(e).__name__, e)
