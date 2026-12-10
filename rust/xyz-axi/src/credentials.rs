const SERVICE: &str = "com.suebwj.xiaoyuzhou.axi.rust";
const ACCOUNT: &str = "personal-axi";

pub struct NativeStore;

impl crate::coordination::CredentialStore for NativeStore {
    fn load(&self) -> Result<Option<(u64, Vec<u8>)>, ()> {
        let Some(bytes) = native::load()? else {
            return Ok(None);
        };
        let mut object: serde_json::Value = serde_json::from_slice(&bytes).map_err(|_| ())?;
        let generation = object
            .get("generation")
            .and_then(serde_json::Value::as_u64)
            .ok_or(())?;
        let credentials = object
            .as_object_mut()
            .and_then(|o| o.remove("credentials"))
            .ok_or(())?;
        let bytes = serde_json::to_vec(&credentials).map_err(|_| ())?;
        Ok(Some((generation, bytes)))
    }

    fn save(&self, generation: u64, secret: &[u8]) -> Result<(), ()> {
        let credentials: serde_json::Value = serde_json::from_slice(secret).map_err(|_| ())?;
        if !credentials.is_object() {
            return Err(());
        }
        let bytes = serde_json::to_vec(
            &serde_json::json!({"generation": generation, "credentials": credentials}),
        )
        .map_err(|_| ())?;
        native::save(&bytes)
    }

    fn delete(&self) -> Result<bool, ()> {
        native::delete()
    }
}

#[cfg(target_os = "macos")]
mod native {
    use super::{ACCOUNT, SERVICE};
    use core_foundation::{
        base::TCFType, data::CFData, dictionary::CFDictionary, string::CFString,
    };
    use security_framework::passwords::{self, PasswordOptions};
    use security_framework_sys::{
        access_control::kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        base::{errSecDuplicateItem, errSecItemNotFound},
        item::kSecValueData,
        keychain_item::{SecItemAdd, SecItemUpdate},
    };
    use std::ptr;

    unsafe extern "C" {
        static kSecAttrAccessible: core_foundation::string::CFStringRef;
    }

    fn query() -> PasswordOptions {
        let mut options = PasswordOptions::new_generic_password(SERVICE, ACCOUNT);
        options.set_access_synchronized(Some(false));
        options
    }

    pub fn load() -> Result<Option<Vec<u8>>, ()> {
        match passwords::generic_password(query()) {
            Ok(bytes) => Ok(Some(bytes)),
            Err(e) if e.code() == errSecItemNotFound => Ok(None),
            Err(_) => Err(()),
        }
    }

    pub fn delete() -> Result<bool, ()> {
        match passwords::delete_generic_password_options(query()) {
            Ok(()) => Ok(true),
            Err(e) if e.code() == errSecItemNotFound => Ok(false),
            Err(_) => Err(()),
        }
    }

    fn attributes(secret: &[u8]) -> Vec<(CFString, core_foundation::base::CFType)> {
        let data_key = unsafe { CFString::wrap_under_get_rule(kSecValueData) };
        let accessible_key = unsafe { CFString::wrap_under_get_rule(kSecAttrAccessible) };
        let accessible =
            unsafe { CFString::wrap_under_get_rule(kSecAttrAccessibleWhenUnlockedThisDeviceOnly) };
        vec![
            (data_key, CFData::from_buffer(secret).into_CFType()),
            (accessible_key, accessible.into_CFType()),
        ]
    }

    pub fn save(secret: &[u8]) -> Result<(), ()> {
        let options = query();
        #[allow(deprecated)]
        let base = &options.query;
        let attributes = attributes(secret);
        let query = CFDictionary::from_CFType_pairs(base);
        let update = CFDictionary::from_CFType_pairs(&attributes);
        let mut status =
            unsafe { SecItemUpdate(query.as_concrete_TypeRef(), update.as_concrete_TypeRef()) };
        if status == errSecItemNotFound {
            let mut add = base.clone();
            add.extend(attributes);
            let add = CFDictionary::from_CFType_pairs(&add);
            status = unsafe { SecItemAdd(add.as_concrete_TypeRef(), ptr::null_mut()) };
            if status == errSecDuplicateItem {
                status = unsafe {
                    SecItemUpdate(query.as_concrete_TypeRef(), update.as_concrete_TypeRef())
                };
            }
        }
        if status == 0 { Ok(()) } else { Err(()) }
    }

    #[cfg(test)]
    mod tests {
        use super::*;
        use core_foundation::boolean::CFBoolean;
        use security_framework_sys::item::kSecAttrSynchronizable;

        // The approved CLI contract requires local-only Keychain attributes without accessing a real item.
        #[test]
        fn keychain_request_disables_sync_and_uses_device_only_accessibility() {
            let key = unsafe { CFString::wrap_under_get_rule(kSecAttrSynchronizable) };
            let options = query();
            #[allow(deprecated)]
            let value = options
                .query
                .iter()
                .find(|(name, _)| name == &key)
                .unwrap()
                .1
                .downcast::<CFBoolean>()
                .unwrap();
            assert!(!bool::from(value));
            let access_key = unsafe { CFString::wrap_under_get_rule(kSecAttrAccessible) };
            let expected = unsafe {
                CFString::wrap_under_get_rule(kSecAttrAccessibleWhenUnlockedThisDeviceOnly)
            };
            let values = attributes(b"synthetic-session");
            let actual = values
                .iter()
                .find(|(name, _)| name == &access_key)
                .unwrap()
                .1
                .downcast::<CFString>()
                .unwrap();
            assert_eq!(actual, expected);
        }
    }
}

#[cfg(any(target_os = "linux", target_os = "windows"))]
mod native {
    use super::{ACCOUNT, SERVICE};
    fn entry() -> Result<keyring::Entry, ()> {
        keyring::Entry::new(SERVICE, ACCOUNT).map_err(|_| ())
    }
    pub fn load() -> Result<Option<Vec<u8>>, ()> {
        match entry()?.get_secret() {
            Ok(value) => Ok(Some(value)),
            Err(keyring::Error::NoEntry) => Ok(None),
            Err(_) => Err(()),
        }
    }
    pub fn delete() -> Result<bool, ()> {
        match entry()?.delete_credential() {
            Ok(()) => Ok(true),
            Err(keyring::Error::NoEntry) => Ok(false),
            Err(_) => Err(()),
        }
    }
    pub fn save(secret: &[u8]) -> Result<(), ()> {
        entry()?.set_secret(secret).map_err(|_| ())
    }
}
