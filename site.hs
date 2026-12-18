--------------------------------------------------------------------------------
{-# LANGUAGE OverloadedStrings #-}
import           Data.Monoid (mappend)
import           Hakyll
import           Hakyll.Core.Compiler (unsafeCompiler)
import           Hakyll.Web.Sass (sassCompiler)
import           Hakyll.Web.Tags (buildTags, tagsRules)
import qualified Text.Pandoc.Filter.Plot as Plot (plotFilter, defaultConfiguration)
import           Text.Pandoc.Definition (Pandoc, Format, Inline(Image), Block(CodeBlock, RawBlock))
import           Text.Pandoc (WriterOptions, ReaderOptions, readerExtensions, writeJSON, readJSON, runPure)
import           Text.Pandoc.Extensions (enableExtension, Extension( Ext_fenced_divs ))
import           Text.Pandoc.Walk (walk, walkM)
import           System.Process (readProcessWithExitCode)
import           System.Exit (ExitCode(..))
import           System.IO (hPutStr, hPutStrLn, hClose, openTempFile, stderr)
import           System.Directory (getTemporaryDirectory, removeFile)
import qualified Data.Text as T
import           Control.Monad ((>=>))
import           Data.Time.Format (formatTime, defaultTimeLocale)
import           Data.Time.Clock (getCurrentTime)
--------------------------------------------------------------------------------


main :: IO ()
main = hakyll $ do
    -- build tag list
    tags <- buildTags "posts/*" (fromCapture "tags/*.html")

    tagsRules tags $ \tag pattern -> do
        let title = "Posts tagged '" ++ tag ++ "'"
        route idRoute
        compile $ do
            posts <- recentFirst =<< loadAll pattern
            let ctx = constField "title" title
                      `mappend` listField "posts" (postCtxWithTags tags) (return posts)
                      `mappend` rootCtx

            makeItem ""
                >>= loadAndApplyTemplate "templates/tag.html" ctx
                >>= loadAndApplyTemplate "templates/default.html" ctx
                >>= relativizeUrls

    match "images/*" $ do
        route   idRoute
        compile copyFileCompiler

    match "plots/*.png" $ do
        route   idRoute
        compile copyFileCompiler

    match "cv.pdf" $ do
        route   idRoute
        compile copyFileCompiler

    match "card.vcf" $ do
        route   idRoute
        compile copyFileCompiler

    match "talks/*.html" $ do
        route   idRoute
        compile copyFileCompiler

    match "css/*.scss" $ do
        route $ setExtension "css"
        let compressCssItem = fmap compressCss
        compile (compressCssItem <$> sassCompiler)

    match "css/*" $ do
        route   idRoute
        compile compressCssCompiler

    match "cv.md" $ do
        route   $ setExtension "html"
        compile $ pandocCompiler
            >>= loadAndApplyTemplate "templates/default.html" rootCtx 
            >>= relativizeUrls

    match "posts/*" $ do
        route $ setExtension "html"
        compile $ customPandocCompiler
            >>= loadAndApplyTemplate "templates/post.html"    (postCtxWithTags tags)
            >>= loadAndApplyTemplate "templates/default.html" (postCtxWithTags tags)
            >>= relativizeUrls

    create ["posts.html"] $ do
        route idRoute
        compile $ do
            posts <- recentFirst =<< loadAll "posts/*"
            let archiveCtx =
                    listField "posts" postCtx (return posts) `mappend`
                    constField "title" "Posts"               `mappend`
                    rootCtx 

            makeItem ""
                >>= loadAndApplyTemplate "templates/archive.html" archiveCtx
                >>= loadAndApplyTemplate "templates/default.html" archiveCtx
                >>= relativizeUrls

    match "index.html" $ do
        route idRoute
        compile $ do
            posts <- recentFirst =<< loadAll "posts/*"
            let indexCtx =
                    listField "posts" postCtx (return posts) `mappend`
                    rootCtx

            getResourceBody
                >>= applyAsTemplate indexCtx
                >>= loadAndApplyTemplate "templates/default.html" indexCtx
                >>= relativizeUrls

    match "card.html" $ do
        route idRoute
        compile $ do
            getResourceBody
                >>= loadAndApplyTemplate "templates/default.html" rootCtx
                >>= relativizeUrls

    match "templates/*" $ compile templateBodyCompiler

    create ["sitemap.xml"] $ do
        route idRoute
        compile $ do
            posts <- recentFirst =<< loadAll "posts/*"
            now <- unsafeCompiler getCurrentTime
            let today = formatTime defaultTimeLocale "%0Y-%m-%d" now
            singlePages <- loadAll (fromList ["index.html", "posts.html", "cv.html"])
            let pages = posts <> singlePages
                sitemapCtx = listField "pages" (postCtx <> constField "today" today) (return pages) `mappend` constField "today" today `mappend` rootCtx
            makeItem ""
                >>= loadAndApplyTemplate "templates/sitemap.xml" sitemapCtx

    create ["robots.txt"] $ do
         route idRoute
         compile $ do
              makeItem ""
                  >>= loadAndApplyTemplate "templates/robots.txt" rootCtx
--------------------------------------------------------------------------------
type Script = String 

transformer
  :: Script         -- e.g. "/absolute/path/filter.py"
  -> ReaderOptions  -- e.g.  defaultHakyllReaderOptions
  -> WriterOptions  -- e.g.  defaultHakyllWriterOptions
  -> (Pandoc -> Compiler Pandoc)
transformer script reader_opts writer_opts pandoc =
    do let Right input_text = runPure (writeJSON writer_opts pandoc)
       output_json <- unixFilter script [] (T.unpack input_text)
       let Right result = runPure (readJSON reader_opts (T.pack output_json))
       return result
--------------------------------------------------------------------------------
customTransform :: Pandoc -> Compiler Pandoc
customTransform p = do
    p'' <- mermaidTransform p
    p' <- unsafeCompiler (Plot.plotFilter Plot.defaultConfiguration (Just "SVG") p'')
    -- plots are saved to plots/, but posts live in posts/, mark absolute so relativizeUrls fixes them
    return $ walk fixPlotUrl p'
  where
    fixPlotUrl (Image attr alt (src, tit))
        | "plots/" `T.isPrefixOf` src = Image attr alt ("/" <> src, tit)
    fixPlotUrl x = x
--------------------------------------------------------------------------------
-- pandoc-plot's mermaid toolkit only renders PNGs, so shell out to mmdc for inline SVG
mermaidTransform :: Pandoc -> Compiler Pandoc
mermaidTransform = walkM render
  where
    render (CodeBlock attr code)
        | "mermaid" `elem` attrClasses attr = unsafeCompiler (renderMermaid attr code)
    render x = pure x
    attrClasses (_, cs, _) = cs
    renderMermaid attr code = do
        -- mmdc <12 can't do stdin/stdout, so round-trip through temp files
        tmp <- getTemporaryDirectory
        (inF, inH) <- openTempFile tmp "diagram.mmd"
        (outF, outH) <- openTempFile tmp "diagram.svg"
        hPutStr inH (T.unpack code) >> hClose inH >> hClose outH
        let ident = "mermaid-" ++ show (foldl (\h c -> h * 31 + fromEnum c) (0 :: Int) (T.unpack code))
        (status, _, err) <- readProcessWithExitCode "mmdc"
            ["-q", "-i", inF, "-o", outF, "-t", "dark", "-b", "transparent", "-I", ident] ""
        svg <- if status == ExitSuccess then fmap Just (readFile outF) else return Nothing
        mapM_ removeFile [inF, outF]
        case svg of
            Just out -> return $ RawBlock "html" (T.pack out)
            Nothing -> do
                hPutStrLn stderr ("mermaid rendering failed: " ++ err)
                -- drop the class so pandoc-plot leaves the source alone instead of making a PNG
                let (attrId, cs, kvs) = attr
                return $ CodeBlock (attrId, filter (/= "mermaid") cs, kvs) code
--------------------------------------------------------------------------------
readerOptions :: ReaderOptions
readerOptions = defaultHakyllReaderOptions { readerExtensions = enableExtension Ext_fenced_divs (readerExtensions defaultHakyllReaderOptions) }

customPandocCompiler :: Compiler (Item String)
customPandocCompiler =
    pandocCompilerWithTransformM readerOptions defaultHakyllWriterOptions (customTransform >=> transformer "./dates.py" readerOptions defaultHakyllWriterOptions)
--------------------------------------------------------------------------------
postCtxWithTags :: Tags -> Context String
postCtxWithTags tags = tagsField "tags" tags `mappend` postCtx
--------------------------------------------------------------------------------
postCtx :: Context String
postCtx =
  dateField "date" "%0Y-%m-%d" `mappend` rootCtx
--------------------------------------------------------------------------------
rootCtx :: Context String
rootCtx =
  defaultContext <> constField "root" "https://andimiller.net"
