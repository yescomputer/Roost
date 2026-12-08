var ExtensionPreprocessingJS = {
    run: function(args) {
        args.completionFunction({url: document.URL});
    },
    finalize: function(args) {
        if (typeof args.errorMessage === "string") {
            window.alert(args.errorMessage);
            return;
        }
        var link = args.deeplink;
        if (typeof link === "string" && link.length <= 8192 && !/[\u0000-\u001F\u007F\\]/.test(link) && /^roost:\/\/(post|user|home|search|notifications|bookmarks|settings|list|community|messages|chat|space|broadcast)([/?]|$)/.test(link)) {
            document.location.href = link;
        }
    }
};
