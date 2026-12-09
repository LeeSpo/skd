#[cfg(target_os = "macos")]
pub fn monospace_families() -> Result<Vec<String>, String> {
    use objc2::MainThreadMarker;
    use objc2_app_kit::{NSFontManager, NSFontTraitMask};

    let main_thread = MainThreadMarker::new()
        .ok_or_else(|| "Listing installed fonts requires the AppKit main thread".to_string())?;
    let manager = NSFontManager::sharedFontManager(main_thread);
    let families = manager.availableFontFamilies();

    Ok(families
        .iter()
        .filter(|family| {
            manager
                .fontWithFamily_traits_weight_size(family, NSFontTraitMask::empty(), 5, 14.0)
                .is_some_and(|font| font.isFixedPitch())
        })
        .map(|family| family.to_string())
        .collect())
}

#[cfg(not(target_os = "macos"))]
pub fn monospace_families() -> Result<Vec<String>, String> {
    Ok(Vec::new())
}
