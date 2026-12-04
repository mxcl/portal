// Run with osascript -l JavaScript after Stargate is installed.
ObjC.import('Foundation')
function run([appPath]) {
    const defaults = $.NSUserDefaults.alloc.initWithSuiteName('com.apple.dock')
    const pins = defaults.arrayForKey('persistent-apps')
    if (!pins || !pins.count) return

    const updated = pins.mutableCopy
    const destination = $.NSURL.fileURLWithPathIsDirectory(appPath, true)
    let changed = false
    for (let index = 0; index < pins.count; index++) {
        const tile = pins.objectAtIndex(index)
        const data = tile.objectForKey('tile-data')
        if (ObjC.unwrap(data.objectForKey('bundle-identifier')) !== 'dev.mxcl.portal') continue
        const file = data.objectForKey('file-data')
        if (ObjC.unwrap(file.objectForKey('_CFURLString')) !== 'file:///Applications/Portal%20Hub.app/') continue

        const newFile = file.mutableCopy
        newFile.setObjectForKey(destination.absoluteString, '_CFURLString')
        const newData = data.mutableCopy
        newData.setObjectForKey(newFile, 'file-data')
        newData.setObjectForKey('Stargate', 'file-label')
        newData.setObjectForKey(destination.bookmarkDataWithOptionsIncludingResourceValuesForKeysRelativeToURLError(0, $(), $(), $()), 'book')
        const newTile = tile.mutableCopy
        newTile.setObjectForKey(newData, 'tile-data')
        updated.replaceObjectAtIndexWithObject(index, newTile)
        changed = true
    }
    if (changed) {
        defaults.setObjectForKey(updated, 'persistent-apps')
        if (!defaults.synchronize()) throw Error('Could not save the Stargate Dock pin')
        return 'updated'
    }
}
