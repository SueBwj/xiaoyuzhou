use std::{
    ffi::OsStr,
    os::windows::{ffi::OsStrExt, io::FromRawHandle},
    path::Path,
    ptr,
};
use windows_sys::Win32::{
    Foundation::{CloseHandle, GENERIC_WRITE, HANDLE, INVALID_HANDLE_VALUE, LocalFree},
    Security::{
        ACCESS_ALLOWED_ACE, ACL_SIZE_INFORMATION, AclSizeInformation,
        Authorization::{
            ConvertSidToStringSidW, ConvertStringSecurityDescriptorToSecurityDescriptorW,
            ConvertStringSidToSidW, GetSecurityInfo, SDDL_REVISION_1, SE_FILE_OBJECT,
        },
        DACL_SECURITY_INFORMATION, EqualSid, GetAce, GetAclInformation,
        GetSecurityDescriptorControl, GetTokenInformation, OWNER_SECURITY_INFORMATION,
        SE_DACL_PROTECTED, TOKEN_QUERY, TOKEN_USER, TokenUser,
    },
    Storage::FileSystem::{
        CreateFileW, FILE_ATTRIBUTE_NORMAL, FILE_DISPOSITION_INFO, FILE_FLAG_BACKUP_SEMANTICS,
        FILE_RENAME_INFO, FILE_SHARE_READ, FILE_SHARE_WRITE, FileDispositionInfo, FileRenameInfo,
        GetVolumeInformationByHandleW, OPEN_EXISTING, READ_CONTROL, SetFileInformationByHandle,
    },
    System::Threading::{GetCurrentProcess, OpenProcessToken},
};

struct OwnedHandle(HANDLE);
impl Drop for OwnedHandle {
    fn drop(&mut self) {
        unsafe {
            CloseHandle(self.0);
        }
    }
}
struct LocalMemory(*mut core::ffi::c_void);
impl Drop for LocalMemory {
    fn drop(&mut self) {
        unsafe {
            LocalFree(self.0);
        }
    }
}
fn wide(s: &OsStr) -> Result<Vec<u16>, &'static str> {
    let value: Vec<u16> = s.encode_wide().collect();
    if value.contains(&0) {
        return Err("Invalid export path");
    }
    Ok(value.into_iter().chain(Some(0)).collect())
}
fn user_sid() -> Result<String, &'static str> {
    unsafe {
        let mut token: HANDLE = ptr::null_mut();
        if OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &mut token) == 0 {
            return Err("Cannot inspect export owner");
        }
        let token = OwnedHandle(token);
        let mut bytes = 0;
        GetTokenInformation(token.0, TokenUser, ptr::null_mut(), 0, &mut bytes);
        if bytes == 0 {
            return Err("Cannot inspect export owner");
        }
        let mut storage = vec![0usize; (bytes as usize).div_ceil(std::mem::size_of::<usize>())];
        if GetTokenInformation(
            token.0,
            TokenUser,
            storage.as_mut_ptr().cast(),
            bytes,
            &mut bytes,
        ) == 0
        {
            return Err("Cannot inspect export owner");
        }
        let user = &*(storage.as_ptr().cast::<TOKEN_USER>());
        let mut text = ptr::null_mut();
        if ConvertSidToStringSidW(user.User.Sid, &mut text) == 0 {
            return Err("Cannot inspect export owner");
        }
        let owned = LocalMemory(text.cast());
        let mut len = 0;
        while *text.add(len) != 0 {
            len += 1;
        }
        let result = String::from_utf16(std::slice::from_raw_parts(text, len))
            .map_err(|_| "Cannot inspect export owner");
        drop(owned);
        result
    }
}

fn verify_private(handle: HANDLE, sid: &str) -> Result<(), &'static str> {
    unsafe {
        const FILE_PERSISTENT_ACLS: u32 = 0x00000008;
        let mut flags = 0;
        if GetVolumeInformationByHandleW(
            handle,
            ptr::null_mut(),
            0,
            ptr::null_mut(),
            ptr::null_mut(),
            &mut flags,
            ptr::null_mut(),
            0,
        ) == 0
            || flags & FILE_PERSISTENT_ACLS == 0
        {
            return Err("Cannot verify private export");
        }
        let mut expected = ptr::null_mut();
        let sid = wide(OsStr::new(sid))?;
        if ConvertStringSidToSidW(sid.as_ptr(), &mut expected) == 0 {
            return Err("Cannot verify private export");
        }
        let expected = LocalMemory(expected);
        let mut owner = ptr::null_mut();
        let mut dacl = ptr::null_mut();
        let mut descriptor = ptr::null_mut();
        if GetSecurityInfo(
            handle,
            SE_FILE_OBJECT,
            OWNER_SECURITY_INFORMATION | DACL_SECURITY_INFORMATION,
            &mut owner,
            ptr::null_mut(),
            &mut dacl,
            ptr::null_mut(),
            &mut descriptor,
        ) != 0
        {
            return Err("Cannot verify private export");
        }
        let descriptor = LocalMemory(descriptor);
        if owner.is_null() || dacl.is_null() || EqualSid(owner, expected.0) == 0 {
            return Err("Cannot verify private export");
        }
        let mut control = 0;
        let mut revision = 0;
        if GetSecurityDescriptorControl(descriptor.0, &mut control, &mut revision) == 0
            || control & SE_DACL_PROTECTED == 0
        {
            return Err("Cannot verify private export");
        }
        let mut info = ACL_SIZE_INFORMATION::default();
        if GetAclInformation(
            dacl,
            (&mut info as *mut ACL_SIZE_INFORMATION).cast(),
            std::mem::size_of::<ACL_SIZE_INFORMATION>() as u32,
            AclSizeInformation,
        ) == 0
            || info.AceCount != 1
        {
            return Err("Cannot verify private export");
        }
        let mut ace = ptr::null_mut();
        if GetAce(dacl, 0, &mut ace) == 0 || ace.is_null() {
            return Err("Cannot verify private export");
        }
        let ace = &*ace.cast::<ACCESS_ALLOWED_ACE>();
        if ace.Header.AceType != 0
            || ace.Header.AceFlags != 0
            || EqualSid((&ace.SidStart as *const u32).cast_mut().cast(), expected.0) == 0
        {
            return Err("Cannot verify private export");
        }
        Ok(())
    }
}

#[repr(C)]
struct UnicodeString {
    length: u16,
    maximum_length: u16,
    buffer: *mut u16,
}
#[repr(C)]
struct ObjectAttributes {
    length: u32,
    root_directory: HANDLE,
    object_name: *mut UnicodeString,
    attributes: u32,
    security_descriptor: *mut core::ffi::c_void,
    security_quality_of_service: *mut core::ffi::c_void,
}
#[repr(C)]
struct IoStatusBlock {
    status: usize,
    information: usize,
}
#[link(name = "ntdll")]
unsafe extern "system" {
    fn NtCreateFile(
        handle: *mut HANDLE,
        access: u32,
        attributes: *mut ObjectAttributes,
        io: *mut IoStatusBlock,
        allocation: *const i64,
        file_attributes: u32,
        share: u32,
        disposition: u32,
        options: u32,
        ea: *const core::ffi::c_void,
        ea_length: u32,
    ) -> i32;
}

fn write_and_publish(
    file: &mut std::fs::File,
    parent: HANDLE,
    sid: &str,
    target: &[u16],
    data: &[u8],
) -> Result<(), &'static str> {
    use std::io::Write;
    use std::os::windows::io::AsRawHandle;
    let handle = file.as_raw_handle().cast();
    unsafe {
        verify_private(handle, sid)
            .and_then(|_| file.write_all(data).map_err(|_| "Cannot write export"))
            .and_then(|_| file.sync_all().map_err(|_| "Cannot sync export"))
            .and_then(|_| {
                let size = std::mem::offset_of!(FILE_RENAME_INFO, FileName)
                    .checked_add(target.len() * 2)
                    .ok_or("Invalid export path")?
                    .max(std::mem::size_of::<FILE_RENAME_INFO>());
                let length = u32::try_from(size).map_err(|_| "Invalid export path")?;
                let mut storage = vec![0usize; size.div_ceil(std::mem::size_of::<usize>())];
                let info = storage.as_mut_ptr().cast::<FILE_RENAME_INFO>();
                (*info).Anonymous.ReplaceIfExists = false;
                (*info).RootDirectory = parent;
                (*info).FileNameLength =
                    u32::try_from(target.len() * 2).map_err(|_| "Invalid export path")?;
                ptr::copy_nonoverlapping(
                    target.as_ptr(),
                    ptr::addr_of_mut!((*info).FileName).cast::<u16>(),
                    target.len(),
                );
                if SetFileInformationByHandle(handle, FileRenameInfo, info.cast(), length) == 0 {
                    return Err("Cannot commit export; destination may already exist");
                }
                Ok(())
            })
    }
}

pub fn write_new(path: &Path, data: &[u8]) -> Result<(), &'static str> {
    let raw: Vec<u16> = path.as_os_str().encode_wide().collect();
    let last = raw
        .rsplit(|c| *c == b'/' as u16 || *c == b'\\' as u16)
        .next();
    if last.is_none_or(|name| name.is_empty() || name == [b'.' as u16]) {
        return Err("Invalid export path");
    }
    let parent = path
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or_else(|| Path::new("."));
    let target = path.file_name().ok_or("Invalid export path")?;
    let target: Vec<u16> = target.encode_wide().collect();
    if target.is_empty() || target.contains(&0) {
        return Err("Invalid export path");
    }
    let parent_wide = wide(parent.as_os_str())?;
    let sid = user_sid()?;
    let sddl = wide(OsStr::new(&format!("O:{sid}D:P(A;;FA;;;{sid})")))?;
    unsafe {
        let parent = CreateFileW(
            parent_wide.as_ptr(),
            READ_CONTROL,
            FILE_SHARE_READ | FILE_SHARE_WRITE,
            ptr::null(),
            OPEN_EXISTING,
            FILE_FLAG_BACKUP_SEMANTICS,
            ptr::null_mut(),
        );
        if parent == INVALID_HANDLE_VALUE {
            return Err("Cannot open export directory");
        }
        let parent = OwnedHandle(parent);
        let mut descriptor = ptr::null_mut();
        if ConvertStringSecurityDescriptorToSecurityDescriptorW(
            sddl.as_ptr(),
            SDDL_REVISION_1,
            &mut descriptor,
            ptr::null_mut(),
        ) == 0
        {
            return Err("Cannot protect export");
        }
        let descriptor = LocalMemory(descriptor);
        let mut name: Vec<u16> = format!(".xyz-axi-{}", uuid::Uuid::new_v4())
            .encode_utf16()
            .collect();
        let length = u16::try_from(name.len() * 2).map_err(|_| "Invalid export path")?;
        let mut unicode = UnicodeString {
            length,
            maximum_length: length,
            buffer: name.as_mut_ptr(),
        };
        let mut attributes = ObjectAttributes {
            length: std::mem::size_of::<ObjectAttributes>() as u32,
            root_directory: parent.0,
            object_name: &mut unicode,
            attributes: 0x40,
            security_descriptor: descriptor.0,
            security_quality_of_service: ptr::null_mut(),
        };
        let mut io = IoStatusBlock {
            status: 0,
            information: 0,
        };
        let mut handle = ptr::null_mut();
        // Relative creation and rename keep both operations on the same opened directory.
        let status = NtCreateFile(
            &mut handle,
            GENERIC_WRITE | READ_CONTROL | 0x00010000 | 0x00100000,
            &mut attributes,
            &mut io,
            ptr::null(),
            FILE_ATTRIBUTE_NORMAL,
            0,
            2,
            0x00200000 | 0x20 | 0x40,
            ptr::null(),
            0,
        );
        if status < 0 || handle.is_null() {
            return Err("Cannot create export");
        }
        let mut file = std::fs::File::from_raw_handle(handle);
        let result = write_and_publish(&mut file, parent.0, &sid, &target, data);
        if result.is_err() {
            let disposition = FILE_DISPOSITION_INFO { DeleteFile: true };
            if SetFileInformationByHandle(
                handle,
                FileDispositionInfo,
                (&disposition as *const FILE_DISPOSITION_INFO).cast(),
                std::mem::size_of::<FILE_DISPOSITION_INFO>() as u32,
            ) == 0
            {
                return Err("Cannot remove temporary export");
            }
        }
        result
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use windows_sys::Win32::Security::{
        ACCESS_ALLOWED_ACE, ACL_SIZE_INFORMATION, AclSizeInformation,
        Authorization::{GetNamedSecurityInfoW, SE_FILE_OBJECT},
        DACL_SECURITY_INFORMATION, GetAce, GetAclInformation, GetSecurityDescriptorControl,
        OWNER_SECURITY_INFORMATION, SE_DACL_PROTECTED,
    };

    unsafe fn sid_string(sid: *mut core::ffi::c_void) -> String {
        unsafe {
            let mut text = ptr::null_mut();
            assert_ne!(ConvertSidToStringSidW(sid, &mut text), 0);
            let owned = LocalMemory(text.cast());
            let mut length = 0;
            while *text.add(length) != 0 {
                length += 1;
            }
            let result = String::from_utf16(std::slice::from_raw_parts(text, length)).unwrap();
            drop(owned);
            result
        }
    }

    #[test]
    fn approved_private_export_rejects_nonexclusive_acl() {
        let dir = tempfile::tempdir().unwrap();
        let path = wide(dir.path().join("nonexclusive.md").as_os_str()).unwrap();
        let sid = user_sid().unwrap();
        let sddl = wide(OsStr::new(&format!("O:{sid}D:P(A;;FA;;;WD)"))).unwrap();
        unsafe {
            let mut descriptor = ptr::null_mut();
            assert_ne!(
                ConvertStringSecurityDescriptorToSecurityDescriptorW(
                    sddl.as_ptr(),
                    SDDL_REVISION_1,
                    &mut descriptor,
                    ptr::null_mut()
                ),
                0
            );
            let descriptor = LocalMemory(descriptor);
            let attributes = windows_sys::Win32::Security::SECURITY_ATTRIBUTES {
                nLength: std::mem::size_of::<windows_sys::Win32::Security::SECURITY_ATTRIBUTES>()
                    as u32,
                lpSecurityDescriptor: descriptor.0,
                bInheritHandle: 0,
            };
            let handle = CreateFileW(
                path.as_ptr(),
                READ_CONTROL | GENERIC_WRITE | 0x00010000,
                0,
                &attributes,
                windows_sys::Win32::Storage::FileSystem::CREATE_NEW,
                FILE_ATTRIBUTE_NORMAL,
                ptr::null_mut(),
            );
            assert_ne!(handle, INVALID_HANDLE_VALUE);
            let mut file = std::fs::File::from_raw_handle(handle);
            let parent_path = wide(dir.path().as_os_str()).unwrap();
            let parent = CreateFileW(
                parent_path.as_ptr(),
                READ_CONTROL,
                FILE_SHARE_READ | FILE_SHARE_WRITE,
                ptr::null(),
                OPEN_EXISTING,
                FILE_FLAG_BACKUP_SEMANTICS,
                ptr::null_mut(),
            );
            assert_ne!(parent, INVALID_HANDLE_VALUE);
            let parent = OwnedHandle(parent);
            let target: Vec<u16> = "published.md".encode_utf16().collect();
            assert!(
                write_and_publish(&mut file, parent.0, &sid, &target, b"private transcript")
                    .is_err()
            );
            assert_eq!(file.metadata().unwrap().len(), 0);
            assert!(!dir.path().join("published.md").exists());
        }
    }

    #[test]
    fn approved_private_export_rejects_directory_style_destination() {
        let dir = tempfile::tempdir().unwrap();
        for separator in ["/", "\\", "/.", "\\."] {
            let mut path = dir.path().join("missing").into_os_string();
            path.push(separator);
            assert!(write_new(Path::new(&path), b"private transcript").is_err());
            assert!(!dir.path().join("missing").exists());
            assert_eq!(std::fs::read_dir(dir.path()).unwrap().count(), 0);
        }
    }

    #[test]
    fn approved_private_export_has_only_user_acl_and_never_overwrites() {
        let dir = tempfile::tempdir().unwrap();
        let output = dir.path().join("speech.md");
        write_new(&output, b"[0 ms] And so, my fellow Americans:\n").unwrap();
        let original = std::fs::read(&output).unwrap();
        unsafe {
            let mut owner = ptr::null_mut();
            let mut dacl = ptr::null_mut();
            let mut descriptor = ptr::null_mut();
            assert_eq!(
                GetNamedSecurityInfoW(
                    wide(output.as_os_str()).unwrap().as_ptr(),
                    SE_FILE_OBJECT,
                    OWNER_SECURITY_INFORMATION | DACL_SECURITY_INFORMATION,
                    &mut owner,
                    ptr::null_mut(),
                    &mut dacl,
                    ptr::null_mut(),
                    &mut descriptor
                ),
                0
            );
            let descriptor = LocalMemory(descriptor);
            assert!(!owner.is_null() && !dacl.is_null());
            let expected = user_sid().unwrap();
            assert_eq!(sid_string(owner), expected);
            let mut control = 0;
            let mut revision = 0;
            assert_ne!(
                GetSecurityDescriptorControl(descriptor.0, &mut control, &mut revision),
                0
            );
            assert_ne!(control & SE_DACL_PROTECTED, 0);
            let mut info = ACL_SIZE_INFORMATION::default();
            assert_ne!(
                GetAclInformation(
                    dacl,
                    (&mut info as *mut ACL_SIZE_INFORMATION).cast(),
                    std::mem::size_of::<ACL_SIZE_INFORMATION>() as u32,
                    AclSizeInformation
                ),
                0
            );
            assert_eq!(info.AceCount, 1);
            let mut ace = ptr::null_mut();
            assert_ne!(GetAce(dacl, 0, &mut ace), 0);
            let ace = &*(ace.cast::<ACCESS_ALLOWED_ACE>());
            assert_eq!(ace.Header.AceType, 0);
            assert_eq!(
                sid_string((&ace.SidStart as *const u32).cast_mut().cast()),
                expected
            );
        }
        assert!(write_new(&output, b"replace").is_err());
        assert_eq!(std::fs::read(&output).unwrap(), original);
        assert_eq!(std::fs::read_dir(dir.path()).unwrap().count(), 1);
    }
}
